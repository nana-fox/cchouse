import AppKit
import CCHCore
import CryptoKit
import Darwin
import Foundation
import Virtualization
import XCTest
import zlib
@testable import CCHouseKit

final class PluginArtifactStoreTests: XCTestCase {
    private static let pluginID = "hello-http"
    private static let archiveURL = "https://cchouse.app/plugins/hello-http.tar.gz"
    private static let issued = "2026-12-01T00:00:00Z"
    private static let expires = "2026-12-02T00:00:00Z"
    private static let fixedNow = Date(timeIntervalSince1970: 1796126400)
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
        FixtureProtocol.handle = nil
    }

    private func paths(in base: URL = FileManager.default.temporaryDirectory) throws -> CCHPaths {
        let root = base.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try DataLayout.prepare(root)
        roots.append(root)
        return CCHPaths(root: root)
    }

    private func store(_ paths: CCHPaths, now: @escaping @Sendable () -> Date = { fixedNow },
                       downloadRetryDelays: [Duration] = TransientNetworkRetry.defaultDelays) -> PluginArtifactStore {
        PluginArtifactStore(paths: paths, keys: [signingKey.publicKey],
                            https: PluginHTTPS(testProtocol: FixtureProtocol.self), now: now,
                            downloadRetryDelays: downloadRetryDelays)
    }

    func testOfficialIndexKeyID() throws {
        XCTAssertEqual(PluginIndex.officialKeys.count, 1)
        let key = try XCTUnwrap(PluginIndex.officialKeys.first)
        let keyID = String(PluginTreeDigest.hex(SHA256.hash(data: key.rawRepresentation)).prefix(16))
        XCTAssertEqual(keyID, "e9a89f25d577e1b2")
    }

    func testIndexSignatureCanonicalEncodingAndTime() throws {
        let paths = try paths()
        let (_, archive) = try makeArchive(in: paths)
        let raw = try payload(archive, serial: UInt64.max)
        let envelope = try signed(raw)
        let keys = [signingKey.publicKey]
        XCTAssertEqual(try PluginIndex.verify(envelope, keys: keys, now: Self.fixedNow).serial, UInt64.max)
        assertFailure(.indexExpired) {
            _ = try PluginIndex.verify(envelope, keys: keys, now: Self.fixedNow.addingTimeInterval(24 * 3600))
        }
        assertFailure(.pluginInvalid) {
            _ = try PluginIndex.verify(envelope, keys: keys, now: Self.fixedNow.addingTimeInterval(-24 * 3600))
        }
        assertFailure(.pluginInvalid) {
            _ = try PluginIndex.verify(envelope, keys: PluginIndex.officialKeys, now: Self.fixedNow)
        }
        let tampered = try [
            signed(raw + Data([32]), using: raw), signed(raw, keyID: "0102030405060708"),
            signed(raw, signature: { $0 + "=" }), signed(raw, signature: Self.noncanonicalBase64),
            signed(Data([0xef, 0xbb, 0xbf]) + raw),
            Data([0xef, 0xbb, 0xbf]) + envelope, envelope + Data([0xff]),
        ]
        for data in tampered {
            assertFailure(.pluginInvalid) { _ = try PluginIndex.verify(data, keys: keys, now: Self.fixedNow) }
        }
        let future = try signed(payload(archive, serial: 1, expires: "2027-03-02T00:00:01Z"))
        assertFailure(.pluginInvalid) { _ = try PluginIndex.verify(future, keys: keys, now: Self.fixedNow) }

        for url in [
            "http://cchouse.app/hello-http", "https://CCHOUSE.APP/hello-http", "https://cchouse.app:/hello-http",
            "https://hello-http@example.invalid/hello-http", "https://cchouse.app:443/hello-http",
            "https://cchouse.app/hello-http#part", "https://cchouse.app/a/%2e%2e/hello-http",
            "https://cchouse.app/a/../hello-http", "https://cchouse.app/hel\\lo-http",
        ] {
            let invalid = try signed(payload(archive, serial: 1, url: url))
            assertFailure(.pluginInvalid) { _ = try PluginIndex.verify(invalid, keys: keys, now: Self.fixedNow) }
        }
    }

    func testHighWaterAndCorruptStatePreserveOriginal() async throws {
        let paths = try paths()
        let (archiveURL, archive) = try makeArchive(in: paths)
        let store = store(paths)
        let first = try signed(payload(archive, serial: 1))
        let second = try signed(payload(archive, serial: 2))
        let index = try await store.acceptSignedIndex(first)
        _ = try await store.acceptSignedIndex(first)
        _ = try await store.acceptSignedIndex(second)
        await assertFailure(.indexRollback) { _ = try await store.acceptSignedIndex(first) }
        let equivocation = try signed(payload(archive, serial: 2, expires: "2026-12-03T00:00:00Z"))
        await assertFailure(.indexRollback) { _ = try await store.acceptSignedIndex(equivocation) }
        await assertFailure(.indexUpdated) {
            _ = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        }

        let broken = Data(#"{"version":2}"#.utf8)
        try FileOps.writeAtomically(broken, to: paths.pluginIndexStateFile, mode: 0o600)
        await assertFailure(.indexStateCorrupt) { _ = try await store.acceptSignedIndex(second) }
        await assertFailure(.indexStateCorrupt) {
            _ = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        }
        let local = try await store.addLocal(archiveURL)
        XCTAssertEqual(local.source, .local)
        XCTAssertEqual(try Data(contentsOf: paths.pluginIndexStateFile), broken)

        try FileOps.writeAtomically(broken, to: paths.pluginLibraryFile, mode: 0o600)
        await assertFailure(.settingsUnreadable) { _ = try await store.addLocal(archiveURL) }
        XCTAssertEqual(try Data(contentsOf: paths.pluginLibraryFile), broken)
    }

    func testSettingsMissingAvailableAndUnreadable() throws {
        let paths = try paths()
        let account = try XCTUnwrap(AccountID(Self.pluginID))
        try FileManager.default.createDirectory(at: paths.accountDir(account), withIntermediateDirectories: true)
        let file = paths.accountPluginsFile(account)
        XCTAssertEqual(AccountPluginSettings.read(account, in: paths), .missing)
        let uuid = UUID()
        let json = #"{"version":1,"account_instance_uuid":"\#(uuid)","plugins":{"hello-http":{"enabled":true}}}"#
        try FileOps.writeAtomically(Data(json.utf8), to: file, mode: 0o600)
        guard case .available(let settings) = AccountPluginSettings.read(account, in: paths) else {
            return XCTFail("valid settings unavailable")
        }
        XCTAssertEqual(settings.accountInstanceUUID, uuid)
        XCTAssertEqual(settings.plugins[Self.pluginID]?.enabled, true)
        for invalid in [json.replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
                        json.replacingOccurrences(of: "true", with: #""true""#),
                        json.replacingOccurrences(of: "true", with: #"true,"other":true"#), "{"] {
            try FileOps.writeAtomically(Data(invalid.utf8), to: file, mode: 0o600)
            XCTAssertEqual(AccountPluginSettings.read(account, in: paths), .unreadable)
            XCTAssertEqual(try Data(contentsOf: file), Data(invalid.utf8))
        }
        try FileOps.writeAtomically(Data(json.utf8), to: file, mode: 0o644)
        XCTAssertEqual(AccountPluginSettings.read(account, in: paths), .unreadable)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: paths.root.appendingPathComponent("missing"))
        XCTAssertEqual(AccountPluginSettings.read(account, in: paths), .unreadable)
    }

    @MainActor
    func testStoppedAccountPreservesCredentialAndResumesUninstallAfterSettingsRepair() async throws {
        let paths = try paths()
        let accountStore = AccountStore(paths: paths, secrets: MemorySecretStore())
        try accountStore.prepareDirectories()
        let id = try XCTUnwrap(AccountID(Self.pluginID))
        let config = try seedFixedAccount(id, in: accountStore)
        let unrelated = try XCTUnwrap(AccountID("hello-http-other"))
        _ = try seedFixedAccount(unrelated, in: accountStore)
        let (archive, _) = try makeArchive(in: paths)
        let model = try AppModel(paths: paths, secrets: accountStore.secrets)
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let entry = try await model.plugins.addLocal(archive.path)
        let selected = PluginAccountSelection(accountFlag: id.rawValue)
        let first = try await model.plugins.enable(entry.id, selection: selected)
        XCTAssertEqual(first.state, .waitingVM)
        XCTAssertFalse(first.listening)
        let credentials = PluginSecrets(paths: paths)
        let initial = try XCTUnwrap(credentials.load(id, plugin: entry.id))
        XCTAssertEqual(first.port, initial.hostPort)
        let secretPath = try XCTUnwrap(paths.pluginSecret(id, pluginID: entry.id))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: secretPath.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: secretPath.deletingLastPathComponent().path)[.posixPermissions] as? Int, 0o700)

        let listed = try JSONEncoder().encode(model.plugins.list())
        XCTAssertFalse(listed.contains(Data(initial.token.utf8)))
        XCTAssertFalse(listed.contains(Data("\"port\"".utf8)))
        let disabled = try await model.plugins.disable(entry.id, selection: selected)
        XCTAssertEqual(disabled.account, id)
        XCTAssertNil(PluginRowSpec.disconnectionFeedback(disabled.hostRestore))
        let second = try await model.plugins.enable(entry.id, selection: selected)
        XCTAssertEqual(second.port, first.port)
        XCTAssertTrue(try credentials.load(id, plugin: entry.id) == initial)

        let settingsPath = paths.accountPluginsFile(id)
        let settings = try Data(contentsOf: settingsPath)
        let broken = Data("{".utf8)
        try FileOps.writeAtomically(broken, to: settingsPath, mode: 0o600)
        XCTAssertThrowsError(try model.store.delete(id)) {
            // "{" names no instance, so the remaining credential cannot be attributed (#346).
            XCTAssertEqual($0 as? PluginSettingsFault, .unprovable)
        }
        XCTAssertEqual(try model.store.load(id), config)
        let partial = try await model.plugins.remove(entry.id)
        XCTAssertEqual(partial, [id])
        XCTAssertEqual(model.plugins.library?.plugins.first?.pendingAccounts, [id])
        XCTAssertEqual(try Data(contentsOf: settingsPath), broken)
        XCTAssertTrue(try credentials.load(id, plugin: entry.id) == initial)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(paths.pluginArtifact(entry.sha256)).path))

        try FileOps.writeAtomically(settings, to: settingsPath, mode: 0o600)
        let otherRuntime = try XCTUnwrap(model.runtime(unrelated))
        let export = try XCTUnwrap(otherRuntime.beginOperation(.exportBackup))
        defer { otherRuntime.finishOperation(export) }
        var revoked = 0
        otherRuntime.onExternalSessionsRevoked = { revoked += 1 }
        await model.plugins.resumePendingRemovals()
        XCTAssertEqual(otherRuntime.operation, export)
        XCTAssertEqual(revoked, 0)
        XCTAssertEqual(model.plugins.library?.plugins.count, 0)
        XCTAssertNil(try credentials.load(id, plugin: entry.id))
        guard case .available(let repaired) = AccountPluginSettings.read(id, in: paths) else {
            return XCTFail("Uninstall discarded account settings")
        }
        XCTAssertNil(repaired.plugins[entry.id])
    }

    @MainActor
    func testFailedStopProofDoesNotScheduleAnotherRemoval() async throws {
        let paths = try paths()
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID(Self.pluginID))
        _ = try seedFixedAccount(id, in: store)
        let (archive, _) = try makeArchive(in: paths)
        let model = try AppModel(paths: paths, secrets: store.secrets)
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let entry = try await model.plugins.addLocal(archive.path)
        _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: id.rawValue))
        let runtime = try XCTUnwrap(model.runtime(id))
        let export = try XCTUnwrap(runtime.beginOperation(.exportBackup))
        do {
            _ = try await model.plugins.remove(entry.id)
            XCTFail("An account with an export permit cannot be removed")
        } catch { XCTAssertEqual(error as? PluginControlError, .busy) }
        runtime.finishOperation(export)
        var revoked = 0
        runtime.onExternalSessionsRevoked = { revoked += 1 }
        await model.plugins.resumePendingRemovals()
        let removing = try XCTUnwrap(model.plugins.library?.plugins.first)
        XCTAssertEqual(removing.state, .removing)
        await assertFailure(.pluginBusy) { _ = try await self.store(paths).addLocal(archive) }
        XCTAssertNil(removing.pendingAccounts)
        XCTAssertEqual(revoked, 0)
        XCTAssertNotNil(try PluginSecrets(paths: paths).load(id, plugin: entry.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(paths.pluginArtifact(entry.sha256)).path))
    }

    @MainActor
    func testPluginControlVMPowerStateMatrix() throws {
        for vm in [AccountRuntime.VMState.stopped, .stopping] {
            XCTAssertEqual(try PluginManager.enableState(vm: vm, projected: .starting, expired: false), .waitingVM)
            XCTAssertEqual(try PluginManager.enableState(vm: vm, projected: .starting, expired: true), .waitingVM)
            XCTAssertEqual(PluginManager.disableTimeout(vm: vm), .seconds(30))
        }
        for vm in [AccountRuntime.VMState.starting, .running] {
            XCTAssertNil(try PluginManager.enableState(vm: vm, projected: .starting, expired: false))
            XCTAssertThrowsError(try PluginManager.enableState(vm: vm, projected: .starting, expired: true)) {
                XCTAssertEqual($0 as? PluginControlError, .timeout)
            }
            for phase in [PluginPhase.running, .paused, .unavailable, .portInUse, .failed, .unsupported, .restartRequired] {
                XCTAssertEqual(try PluginManager.enableState(vm: vm, projected: phase, expired: false), phase)
            }
        }
        XCTAssertEqual(PluginManager.disableTimeout(vm: .starting), .seconds(30))
        XCTAssertEqual(PluginManager.disableTimeout(vm: .running), .seconds(10))
    }

    func testDeleteReplayDoesNotRemoveRecreatedAccountCredential() throws {
        let paths = try paths()
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID(Self.pluginID))
        _ = try seedFixedAccount(id, in: store)
        let credentials = PluginSecrets(paths: paths)
        let prior = AccountPluginSettings()
        try prior.write(id, in: paths)
        _ = try credentials.create(id, plugin: Self.pluginID, instance: prior.accountInstanceUUID)
        let accountCredentials = paths.pluginSecretsDir.appendingPathComponent(id.rawValue, isDirectory: true)
        store.diskCheckpoint = { point in
            if point == "delete.hide" { _ = chmod(accountCredentials.path, 0o755) }
        }
        XCTAssertThrowsError(try store.delete(id)) {
            guard case AccountStore.StoreError.deleteCleanup = $0 else { return XCTFail("Delete did not commit") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.accountDir(id).path))
        XCTAssertEqual(chmod(accountCredentials.path, 0o700), 0)
        store.diskCheckpoint = { _ in }
        let recreated = try seedFixedAccount(id, in: store)
        let fresh = AccountPluginSettings()
        try fresh.write(id, in: paths)
        let current = try credentials.create(id, plugin: Self.pluginID, instance: fresh.accountInstanceUUID)
        XCTAssertNotEqual(fresh.accountInstanceUUID, prior.accountInstanceUUID)
        XCTAssertTrue(store.recoverInterruptedTransactions().cleanupFailures.isEmpty)
        XCTAssertEqual(try store.load(id), recreated)
        XCTAssertTrue(try credentials.load(id, plugin: Self.pluginID) == current)
    }

    private func seedFixedAccount(_ id: AccountID, in store: AccountStore) throws -> AccountConfig {
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: false)
        return try store.save(AccountConfig(id: id, displayName: "Hello HTTP", macAddress: "02:11:22:33:44:55",
                                           cpus: 2, memoryMiB: 2048, network: .fixedNode,
                                           proxy: .init(mode: "single", proto: "socks5", endpointLabel: "hello-http",
                                                        keychainRef: AccountConfig.keychainRef(for: id)), machineIdB64: "AAAA"))
    }

    func testOfficialDownloadResumeAndAtomicPublish() async throws {
        let paths = try paths()
        let (archiveURL, archive) = try makeArchive(in: paths)
        let store = store(paths)
        let envelope = try signed(payload(archive, serial: 1))
        let breakpoint = archive.count / 2
        let sha256 = Self.digest(archive)
        FixtureProtocol.handle = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "cchouse")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertFalse(request.httpShouldHandleCookies)
            if request.url == PluginIndex.officialV2URL { return .init(status: 404, body: Data()) }
            if request.url == PluginIndex.officialURL { return .init(body: envelope) }
            XCTAssertEqual(request.url?.absoluteString, Self.archiveURL)
            if request.value(forHTTPHeaderField: "Range") == nil {
                return .init(body: archive.prefix(breakpoint))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=\(breakpoint)-")
            return .init(status: 206, headers: ["Content-Range": "bytes \(breakpoint)-\(archive.count - 1)/\(archive.count)"],
                         body: archive.suffix(from: breakpoint))
        }

        let index = try await store.fetchOfficialIndex()
        await assertFailure(.invalidDownload) {
            _ = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        }
        let partial = paths.pluginPartDir.appendingPathComponent("\(sha256).part")
        XCTAssertEqual(try Data(contentsOf: partial), archive.prefix(breakpoint))
        let item = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        XCTAssertEqual(item.source, .official)
        XCTAssertEqual(item.sha256, sha256)
        // Independently computed from the fixture's three file contents and four directory records.
        let expectedTreeSHA256 = "4f47243c2dc9b552070efa2f5062aca5a81ed71585198e40daa0589f2f826b07"
        XCTAssertEqual(item.treeSHA256, expectedTreeSHA256)
        let lib = try await store.library()
        XCTAssertEqual(lib.plugins, [item])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: paths.pluginPartDir.path).isEmpty)
        let published = try XCTUnwrap(paths.pluginArtifact(sha256))
        try assertPublishedTree(published)
        let shared = try PluginArtifactStore.prepareShare(in: paths)
        let sharedRoot = try XCTUnwrap(PluginDirectory.openRoot(shared.url, prepare: false))
        let artifactRoot = try XCTUnwrap(sharedRoot.openDirectory(sha256, mode: 0o555))
        let directory = try XCTUnwrap(PluginDirectory.openRoot(paths.root, prepare: false))
        let tar = try directory.createFile("hello-http.tar")
        try PluginTar.inflateArchive(FileHandle(forReadingFrom: archiveURL), size: archive.count, to: tar)
        try PluginArtifactTree(tar: tar).verifyPublished(artifactRoot, expectedDigest: expectedTreeSHA256)
        await assertFailure(.alreadyInstalled) {
            _ = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        }
    }

    func testOfficialDownloadRetriesTransientURLErrorAndPreservesResumeOffset() async throws {
        let paths = try paths()
        let (_, archive) = try makeArchive(in: paths)
        let store = store(paths, downloadRetryDelays: [.zero, .zero])
        let envelope = try signed(payload(archive, serial: 1))
        let breakpoint = archive.count / 2
        let sha256 = Self.digest(archive)
        let partial = paths.pluginPartDir.appendingPathComponent("\(sha256).part")
        let archiveAttempts = NSLock()
        var attemptCount = 0
        var ranges: [String?] = []

        FixtureProtocol.handle = { request in
            if request.url == PluginIndex.officialV2URL { return .init(status: 404, body: Data()) }
            if request.url == PluginIndex.officialURL { return .init(body: envelope) }
            XCTAssertEqual(request.url?.absoluteString, Self.archiveURL)
            let range = request.value(forHTTPHeaderField: "Range")
            let attempt = archiveAttempts.withLock { () -> Int in
                attemptCount += 1
                ranges.append(range)
                return attemptCount
            }
            if attempt == 1 {
                // Deliver first half, wait until PluginHTTPS writes it to disk, then drop mid-stream.
                return .init(status: 200,
                             headers: [
                                 "Content-Type": "application/octet-stream",
                                 "Content-Length": "\(archive.count)",
                             ],
                             body: archive.prefix(breakpoint),
                             error: URLError(.networkConnectionLost),
                             waitBeforeError: {
                                 let deadline = Date().addingTimeInterval(2)
                                 while Date() < deadline {
                                     let size = (try? FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.intValue ?? 0
                                     if size >= breakpoint { break }
                                     Thread.sleep(forTimeInterval: 0.005)
                                 }
                             })
            }
            if attempt == 2 {
                // Second transient failure before response must still preserve the partial offset on disk.
                XCTAssertEqual(range, "bytes=\(breakpoint)-")
                return .init(body: Data(), error: URLError(.timedOut))
            }
            XCTAssertEqual(range, "bytes=\(breakpoint)-")
            return .init(status: 206,
                         headers: ["Content-Range": "bytes \(breakpoint)-\(archive.count - 1)/\(archive.count)"],
                         body: archive.suffix(from: breakpoint))
        }

        let index = try await store.fetchOfficialIndex()
        let item = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        XCTAssertEqual(item.sha256, sha256)
        XCTAssertEqual(attemptCount, 3)
        XCTAssertEqual(ranges, [nil, "bytes=\(breakpoint)-", "bytes=\(breakpoint)-"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: paths.pluginPartDir.path).isEmpty)
    }

    func testOfficialDownloadRetriesTLSHandshakeErrorAndDoesNotRetryHTTP404() async throws {
        let paths = try paths()
        let (_, archive) = try makeArchive(in: paths)
        let store = store(paths, downloadRetryDelays: [.zero, .zero])
        let envelope = try signed(payload(archive, serial: 1))
        let sha256 = Self.digest(archive)
        let lock = NSLock()
        var archiveRequests = 0

        // 1. HTTP 404 must fail immediately without retrying.
        FixtureProtocol.handle = { request in
            if request.url == PluginIndex.officialV2URL { return .init(status: 404, body: Data()) }
            if request.url == PluginIndex.officialURL { return .init(body: envelope) }
            lock.withLock { archiveRequests += 1 }
            return .init(status: 404, body: Data())
        }
        let index = try await store.fetchOfficialIndex()
        await assertFailure(.invalidDownload) {
            _ = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        }
        XCTAssertEqual(archiveRequests, 1, "HTTP 404 must not trigger retries")

        // 2. Transient TLS -9816 error retries and succeeds.
        archiveRequests = 0
        let tls9816 = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorSecureConnectionFailed,
            userInfo: ["_kCFStreamErrorDomainKey": 3, "_kCFStreamErrorCodeKey": -9816]
        )
        FixtureProtocol.handle = { request in
            if request.url == PluginIndex.officialV2URL { return .init(status: 404, body: Data()) }
            if request.url == PluginIndex.officialURL { return .init(body: envelope) }
            let attempt = lock.withLock { () -> Int in
                archiveRequests += 1
                return archiveRequests
            }
            if attempt == 1 {
                return .init(body: Data(), error: tls9816)
            }
            return .init(body: archive)
        }
        let item = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        XCTAssertEqual(item.sha256, sha256)
        XCTAssertEqual(archiveRequests, 2)

        // 3. Exhausted retries surface the URLError and preserve partial bytes without truncating.
        let paths2 = try self.paths()
        let (_, archive2) = try makeArchive(in: paths2)
        let store2 = self.store(paths2, downloadRetryDelays: [.zero, .zero])
        let envelope2 = try signed(payload(archive2, serial: 1))
        let sha2 = Self.digest(archive2)
        let part2 = paths2.pluginPartDir.appendingPathComponent("\(sha2).part")
        let bp2 = archive2.count / 2
        archiveRequests = 0
        FixtureProtocol.handle = { request in
            if request.url == PluginIndex.officialV2URL { return .init(status: 404, body: Data()) }
            if request.url == PluginIndex.officialURL { return .init(body: envelope2) }
            let attempt = lock.withLock { () -> Int in
                archiveRequests += 1
                return archiveRequests
            }
            if attempt == 1 {
                return .init(status: 200,
                             headers: ["Content-Type": "application/octet-stream", "Content-Length": "\(archive2.count)"],
                             body: archive2.prefix(bp2),
                             error: URLError(.networkConnectionLost),
                             waitBeforeError: {
                                 let deadline = Date().addingTimeInterval(2)
                                 while Date() < deadline {
                                     let size = (try? FileManager.default.attributesOfItem(atPath: part2.path)[.size] as? NSNumber)?.intValue ?? 0
                                     if size >= bp2 { break }
                                     Thread.sleep(forTimeInterval: 0.005)
                                 }
                             })
            }
            return .init(body: Data(), error: URLError(.timedOut))
        }
        let index2 = try await store2.fetchOfficialIndex()
        do {
            _ = try await store2.installOfficial(id: Self.pluginID, from: index2, appVersion: "1.0.0")
            XCTFail("expected exhausted retry URLError")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertEqual(archiveRequests, 3)
        XCTAssertEqual(try Data(contentsOf: part2), archive2.prefix(bp2))
    }

    func testOfficialDownloadFallback200DropPreservesPartialBytesAndAllowsLaterResume() async throws {
        let paths = try self.paths()
        let (_, archive) = try makeArchive(in: paths)
        let store = self.store(paths, downloadRetryDelays: [.zero, .zero])
        let envelope = try signed(payload(archive, serial: 1))
        let breakpoint = archive.count / 2
        let sha256 = Self.digest(archive)
        let partial = paths.pluginPartDir.appendingPathComponent("\(sha256).part")
        try FileManager.default.createDirectory(at: paths.pluginPartDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileOps.writeAtomically(archive.prefix(breakpoint), to: partial, mode: 0o600)

        let lock = NSLock()
        var attemptCount = 0
        var ranges: [String?] = []
        var observedSizeAfter200Drop = -1

        FixtureProtocol.handle = { request in
            if request.url == PluginIndex.officialV2URL { return .init(status: 404, body: Data()) }
            if request.url == PluginIndex.officialURL { return .init(body: envelope) }
            let range = request.value(forHTTPHeaderField: "Range")
            let attempt = lock.withLock { () -> Int in
                attemptCount += 1
                ranges.append(range)
                return attemptCount
            }
            if attempt == 1 {
                // Server ignores Range, falls back to 200 OK full response, sends fewer bytes than breakpoint, and drops.
                XCTAssertEqual(range, "bytes=\(breakpoint)-")
                return .init(status: 200,
                             headers: [
                                 "Content-Type": "application/octet-stream",
                                 "Content-Length": "\(archive.count)",
                             ],
                             body: archive.prefix(max(1, breakpoint / 4)),
                             error: URLError(.networkConnectionLost),
                             waitBeforeError: {
                                 Thread.sleep(forTimeInterval: 0.03)
                             })
            }
            // Before serving attempt 2, original .part file must still hold all `breakpoint` bytes untouched.
            let currentBytes = (try? Data(contentsOf: partial)) ?? Data()
            lock.withLock { observedSizeAfter200Drop = currentBytes.count }
            XCTAssertEqual(currentBytes, archive.prefix(breakpoint))
            XCTAssertEqual(range, "bytes=\(breakpoint)-")
            return .init(status: 206,
                         headers: ["Content-Range": "bytes \(breakpoint)-\(archive.count - 1)/\(archive.count)"],
                         body: archive.suffix(from: breakpoint))
        }

        let index = try await store.fetchOfficialIndex()
        let item = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        XCTAssertEqual(item.sha256, sha256)
        XCTAssertEqual(attemptCount, 2)
        XCTAssertEqual(observedSizeAfter200Drop, breakpoint)
        XCTAssertEqual(ranges, ["bytes=\(breakpoint)-", "bytes=\(breakpoint)-"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: paths.pluginPartDir.path).isEmpty)

        // Also verify a complete 200 OK fallback atomically replaces the partial file and publishes cleanly.
        let paths2 = try self.paths()
        let (_, archive2) = try makeArchive(in: paths2)
        let store2 = self.store(paths2, downloadRetryDelays: [.zero])
        let envelope2 = try signed(payload(archive2, serial: 1))
        let sha2 = Self.digest(archive2)
        let partial2 = paths2.pluginPartDir.appendingPathComponent("\(sha2).part")
        try FileManager.default.createDirectory(at: paths2.pluginPartDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileOps.writeAtomically(Data(repeating: 0xAA, count: archive2.count / 2), to: partial2, mode: 0o600)
        FixtureProtocol.handle = { request in
            if request.url == PluginIndex.officialV2URL { return .init(status: 404, body: Data()) }
            if request.url == PluginIndex.officialURL { return .init(body: envelope2) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=\(archive2.count / 2)-")
            return .init(status: 200, body: archive2)
        }
        let index2 = try await store2.fetchOfficialIndex()
        let item2 = try await store2.installOfficial(id: Self.pluginID, from: index2, appVersion: "1.0.0")
        XCTAssertEqual(item2.sha256, sha2)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: paths2.pluginPartDir.path).isEmpty)
    }

    @MainActor
    func testMagpieTrialKeepsWorkspaceAndOldServiceAvailable() async throws {
        for healthy in [true, false, nil] {
            try await checkMagpieTrial(healthy)
        }
    }

    @MainActor
    private func checkMagpieTrial(_ healthy: Bool?) async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let id = "magpie"
        let (url, _) = try makeArchive(in: paths, id: id)
        let old = try await artifacts.addLocal(url)
        let (_, update) = try makeArchive(in: paths, version: "0.2.0", id: id)
        FixtureProtocol.handle = { _ in .init(body: update) }
        let index = try await artifacts.acceptSignedIndex(signed(payload(update, serial: 1, version: "0.2.0", id: id)))
        let approval = try XCTUnwrap(LocalReplacement(old, XCTUnwrap(index.plugins.first), appVersion: "1.0.0"))
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let rt = try XCTUnwrap(model.runtimes.first)
        model.selectedID = rt.id
        _ = try await manager.enable(id, selection: .init(accountFlag: rt.id.rawValue))
        let service = PluginTestService()
        defer { service.stop(rt) }
        try await service.start(rt, entry: old, trial: true)
        if healthy == false {
            model.showService(id, in: rt)
            XCTAssertEqual(model.serviceID, id)
        } else {
            model.tab = .terminal
            model.imeVisible = true
        }
        let task = Task { @MainActor in
            try await manager.update(id, from: index, appVersion: "1.0.0", confirmed: approval, stopTimeout: .seconds(4))
        }
        defer { task.cancel() }
        let trial = try await service.nextSync()
        XCTAssertEqual(trial["op"] as? String, "plugin_trial")
        let item = try XCTUnwrap(trial["item"] as? [String: Any])
        XCTAssertEqual(item["sha256"] as? String, approval.sha256)
        rt.objectWillChange.send()
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        XCTAssertNil(rt.lifecycleRefusal)
        XCTAssertNil(model.store.reserve(.exportBackup, for: rt.id))
        XCTAssertNil(model.store.reserve(.reset, for: rt.id))
        XCTAssertNil(rt.pluginBeingEdited)
        XCTAssertEqual(rt.powerControl.shutdownRefusal, AccountTxn.Kind.configurePlugin.status)
        XCTAssertEqual(rt.powerControl.restartRefusal, AccountTxn.Kind.configurePlugin.status)
        XCTAssertTrue(rt.plugins.proxy.forwarding(id))
        XCTAssertTrue(model.canSelectWorkspaceTab(.browser))
        if healthy == false {
            XCTAssertEqual(model.serviceID, id)
        } else {
            XCTAssertEqual(model.visibleTab, .terminal)
            XCTAssertTrue(model.imeVisible)
        }
        if let healthy {
            rt.guest.handle(try JSONSerialization.data(withJSONObject: [
                "id": try XCTUnwrap(trial["id"]), "ok": true, "guestd_boot_id": try XCTUnwrap(trial["guestd_boot_id"]),
                "sha256": approval.sha256, "tree_sha256": try XCTUnwrap(item["tree_sha256"]), "clean": true, "healthy": healthy
            ]))
        } else {
            rt.guest.close()
        }
        if healthy == true {
            let stop = try await service.nextSync()
            XCTAssertEqual(stop["stop_ids"] as? [String], [id])
            try service.acknowledge(stop, in: rt, id: id, running: false)
            let current = try await task.value
            XCTAssertEqual(current.sha256, approval.sha256)
            let restart = try await service.nextSync()
            try service.acknowledge(restart, in: rt, id: id, running: true)
        } else {
            do { _ = try await task.value; XCTFail("Expected refusal") }
            catch {
                XCTAssertEqual(error as? PluginManager.UpdateFailure,
                               healthy == false ? .trialFailed(rt.config.displayName) : .trialUnconfirmed(rt.config.displayName))
            }
            XCTAssertEqual(manager.library?.plugins, [old])
            if healthy == false { XCTAssertTrue(rt.plugins.proxy.forwarding(id)) }
        }
        XCTAssertNil(rt.lifecycleRefusal)
        XCTAssertNil(rt.powerControl.shutdownRefusal)
        let permit = try XCTUnwrap(model.store.reserve(.exportBackup, for: rt.id))
        model.store.release(permit)
    }

    private func magpieUpdateFixture(_ paths: CCHPaths, artifacts: PluginArtifactStore) async throws
        -> (PluginLibrary.Entry, PluginIndex) {
        let id = "magpie"
        let (_, archive) = try makeArchive(in: paths, id: id)
        FixtureProtocol.handle = { _ in .init(body: archive) }
        let first = try await artifacts.acceptSignedIndex(signed(payload(archive, serial: 1, id: id)))
        let old = try await artifacts.installOfficial(id: id, from: first, appVersion: "1.0.0")
        let (_, update) = try makeArchive(in: paths, version: "0.2.0", id: id)
        FixtureProtocol.handle = { _ in .init(body: update) }
        let index = try await artifacts.acceptSignedIndex(signed(payload(update, serial: 2, version: "0.2.0", id: id)))
        return (old, index)
    }

    @MainActor
    func testMagpieTrialReconnectBeforePingAndManualRetry() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await magpieUpdateFixture(paths, artifacts: artifacts)
        let id = old.id
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let accounts = model.runtimes.sorted { $0.id < $1.id }
        let rt = try XCTUnwrap(accounts.first)
        let other = try XCTUnwrap(accounts.last)
        other.config.displayName = "Other"
        for account in accounts {
            _ = try await manager.enable(id, selection: .init(accountFlag: account.id.rawValue))
        }
        let settings = accounts.map { AccountPluginSettings.read($0.id, in: paths) }
        let service = PluginTestService(), second = PluginTestService()
        defer { service.stop(rt); second.stop(other) }
        try await service.start(rt, entry: old, trial: true)
        try await second.start(other, entry: old, trial: true)
        rt.wireGuestReady(for: try XCTUnwrap(rt.readyVM))

        func attempt() -> Task<PluginLibrary.Entry, Error> {
            Task { @MainActor in
                try await manager.update(id, from: index, appVersion: "1.0.0", stopTimeout: .seconds(4))
            }
        }
        func expect(_ task: Task<PluginLibrary.Entry, Error>, _ failure: PluginManager.UpdateFailure,
                    line: UInt = #line) async {
            do { _ = try await task.value; XCTFail("Expected refusal", line: line) }
            catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, failure, line: line) }
            XCTAssertEqual(manager.library?.plugins, [old], line: line)
            XCTAssertEqual(accounts.map { AccountPluginSettings.read($0.id, in: paths) }, settings, line: line)
            XCTAssertTrue(accounts.allSatisfy { $0.pluginEdit == nil }, line: line)
            XCTAssertNil(manager.activeTrialID, line: line)
        }
        func ping(_ account: AccountRuntime, _ sweep: String, _ capabilities: [String]) {
            account.plugins.receivePing(["guestd_boot_id": .string(String(repeating: "a", count: 32)),
                                         "plugin_sweep_state": .string(sweep),
                                         "capabilities": .array(capabilities.map { .string($0) })],
                                        scheduleReconcile: false)
        }
        let ready = ["plugin_host", "plugin_trial_v1"]
        let pending = PluginManager.UpdateFailure.trialUnconfirmed(rt.config.displayName)
        let interrupted = attempt()
        let request = try await service.nextSync()
        XCTAssertEqual(request["op"] as? String, "plugin_trial")
        // Replace the channel in the same actor turn, before the failed request can resume.
        try service.connectBeforePing(rt)
        XCTAssertTrue(rt.guest.isConnected)
        await expect(interrupted, pending)
        await expect(attempt(), pending)
        ping(rt, "sweeping", [])
        await expect(attempt(), pending)
        ping(rt, "clean", [])
        XCTAssertNil(rt.plugins.supportsGuest)
        await expect(attempt(), pending)
        ping(rt, "clean", ready)

        let busy = attempt()
        let retry = try await service.nextSync()
        XCTAssertEqual(retry["op"] as? String, "plugin_trial")
        rt.guest.handle(try JSONSerialization.data(withJSONObject: [
            "id": try XCTUnwrap(retry["id"]), "ok": false, "error": "busy", "code": "busy"
        ]))
        await expect(busy, pending)
        XCTAssertTrue(other.plugins.proxy.forwarding(id))

        func pass(_ request: [String: Any], in account: AccountRuntime) throws {
            XCTAssertEqual(request["op"] as? String, "plugin_trial")
            let item = try XCTUnwrap(request["item"] as? [String: Any])
            account.guest.handle(try JSONSerialization.data(withJSONObject: [
                "id": try XCTUnwrap(request["id"]), "ok": true, "guestd_boot_id": try XCTUnwrap(request["guestd_boot_id"]),
                "sha256": try XCTUnwrap(item["sha256"]), "tree_sha256": try XCTUnwrap(item["tree_sha256"]),
                "clean": true, "healthy": true
            ]))
        }
        // A capability lost during this attempt is only definitive for the next attempt.
        let changed = attempt()
        let trial = try await service.nextSync()
        ping(other, "clean", ["plugin_host"])
        try pass(trial, in: rt)
        await expect(changed, .trialUnconfirmed(other.config.displayName))
        await expect(attempt(), .trialUnsupported(other.config.displayName))

        ping(other, "clean", ready)
        let recovered = attempt()
        try pass(await service.nextSync(), in: rt)
        try pass(await second.nextSync(), in: other)
        for (peer, account) in [(service, rt), (second, other)] {
            let stop = try await peer.nextSync()
            XCTAssertEqual(stop["stop_ids"] as? [String], [id])
            try peer.acknowledge(stop, in: account, id: id, running: false)
        }
        let replacement = try await recovered.value
        XCTAssertEqual(replacement.version, "0.2.0")
        for (peer, account) in [(service, rt), (second, other)] {
            try peer.acknowledge(await peer.nextSync(), in: account, id: id, running: true)
            XCTAssertTrue(account.plugins.proxy.forwarding(id))
        }
        XCTAssertEqual(accounts.map { AccountPluginSettings.read($0.id, in: paths) }, settings)
    }

    @MainActor
    func testDisabledMagpieManualUpdateRefreshesPendingProbeWithoutEnabling() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await magpieUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let rt = try XCTUnwrap(model.runtimes.first)
        let selection = PluginAccountSelection(accountFlag: rt.id.rawValue)
        _ = try await manager.enable(old.id, selection: selection)
        _ = try await manager.disable(old.id, selection: selection)
        let settings = AccountPluginSettings.read(rt.id, in: paths)
        let service = PluginTestService()
        defer { service.stop(rt) }
        try service.connectBeforePing(rt)
        rt.pluginShareRoot = try PluginArtifactStore.prepareShare(in: paths)
        rt.readyVM = UUID()
        rt.bootedMode = .fixedNode
        rt.vmState = .running
        let boot = String(repeating: "a", count: 32)
        rt.plugins.receivePing(["guestd_boot_id": .string(boot), "plugin_sync_generation": .unsigned(0),
                                "plugin_sweep_state": .string("sweeping"), "capabilities": .array([])])
        XCTAssertFalse(rt.plugins.projection(old).enabled)
        XCTAssertFalse(rt.guest.hasPendingRequests)

        for ready in [false, true] {
            let attempt = Task { @MainActor in
                try await manager.update(old.id, from: index, appVersion: "1.0.0")
            }
            defer { attempt.cancel() }
            let ping = try await service.nextSync()
            XCTAssertEqual(ping["op"] as? String, "ping")
            rt.guest.handle(try JSONSerialization.data(withJSONObject: [
                "id": try XCTUnwrap(ping["id"]), "ok": true, "guestd_boot_id": boot,
                "plugin_sync_generation": 0, "plugin_sweep_state": "clean",
                "capabilities": ready ? ["plugin_host", "plugin_trial_v1"] : []
            ]))
            if !ready {
                do { _ = try await attempt.value; XCTFail("Expected a pending probe") }
                catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .trialUnconfirmed(rt.config.displayName)) }
                XCTAssertEqual(manager.library?.plugins, [old])
            } else {
                let trial = try await service.nextSync()
                XCTAssertEqual(trial["op"] as? String, "plugin_trial")
                let item = try XCTUnwrap(trial["item"] as? [String: Any])
                rt.guest.handle(try JSONSerialization.data(withJSONObject: [
                    "id": try XCTUnwrap(trial["id"]), "ok": true, "guestd_boot_id": boot,
                    "sha256": try XCTUnwrap(item["sha256"]), "tree_sha256": try XCTUnwrap(item["tree_sha256"]),
                    "clean": true, "healthy": true
                ]))
                let replacement = try await attempt.value
                XCTAssertEqual(replacement.version, "0.2.0")
            }
            XCTAssertEqual(AccountPluginSettings.read(rt.id, in: paths), settings)
            XCTAssertFalse(rt.plugins.mayHaveStarted.contains(old.id))
            XCTAssertFalse(rt.plugins.proxy.forwarding(old.id))
            XCTAssertFalse(rt.guest.hasPendingRequests)
        }
    }

    @MainActor
    func testCancelMagpieTrialShowsPendingUntilReplyAndAllowsImmediateRetry() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let id = "magpie"
        let (_, archive) = try makeArchive(in: paths, id: id)
        FixtureProtocol.handle = { _ in .init(body: archive) }
        let first = try await artifacts.acceptSignedIndex(signed(payload(archive, serial: 1, id: id)))
        let old = try await artifacts.installOfficial(id: id, from: first, appVersion: "1.0.0")
        let (_, update) = try makeArchive(in: paths, version: "0.2.0", id: id)
        let envelope = try signed(payload(update, serial: 2, version: "0.2.0", id: id))
        FixtureProtocol.handle = { request in
            if request.url == PluginIndex.officialV2URL { return .init(status: 404, body: Data()) }
            return .init(body: request.url == PluginIndex.officialURL ? envelope : update)
        }
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        model.plugins = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let rt = try XCTUnwrap(model.runtimes.first)
        let other = try XCTUnwrap(model.runtimes.last)
        model.selectedID = rt.id
        _ = try await model.plugins.enable(id, selection: .init(accountFlag: rt.id.rawValue))
        let settings = model.runtimes.map { AccountPluginSettings.read($0.id, in: paths) }
        let service = PluginTestService()
        defer { service.stop(rt) }
        try await service.start(rt, entry: old, trial: true)
        let catalog = model.extensionsCatalog
        catalog.artifactsOverride = artifacts
        model.sheet = .extensions
        catalog.load()
        defer { catalog.cancelDownload(id); model.sheet = nil }

        func row() throws -> ExtensionsSheetSpec.Row {
            let spec = ExtensionsSheetSpec.derive(listing: catalog.listing,
                library: ExtensionsCatalog.installedItems(model.store.pluginLibrary),
                updateVersions: catalog.updateVersions, updating: catalog.updating, account: catalog.accountContext)
            return try XCTUnwrap(spec.rows.first { $0.id == id })
        }
        func waitForList() async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline {
                if case .loaded = catalog.listing, catalog.updating[id] == nil { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Update or list refresh did not finish")
        }
        try await waitForList()
        // A cancelled trial can still report success or failure. Then fail a real retry and recover.
        for (cancel, healthy) in [(true, true), (true, false), (false, false), (false, true)] {
            XCTAssertEqual(try row().action, .update)
            catalog.update(id)
            let trial = try await service.nextSync()
            XCTAssertEqual(trial["op"] as? String, "plugin_trial")
            let item = try XCTUnwrap(trial["item"] as? [String: Any])
            XCTAssertNil(catalog.notice)
            XCTAssertTrue(try row().actionTitle.hasPrefix("正在更新"))
            if cancel {
                catalog.cancelDownload(id)
                XCTAssertEqual(try row().actionTitle, "正在取消，等待环境结束检查…")
                catalog.cancelDownload(id)
                catalog.update(id)
                model.sheet = nil
                model.sheet = .extensions
                catalog.load()
                XCTAssertEqual(try row().actionTitle, "正在取消，等待环境结束检查…")
                XCTAssertTrue(rt.plugins.proxy.forwarding(id))
                XCTAssertEqual(model.plugins.library?.plugins, [old])
            }
            rt.guest.handle(try JSONSerialization.data(withJSONObject: [
                "id": try XCTUnwrap(trial["id"]), "ok": true, "guestd_boot_id": try XCTUnwrap(trial["guestd_boot_id"]),
                "sha256": try XCTUnwrap(item["sha256"]), "tree_sha256": try XCTUnwrap(item["tree_sha256"]),
                "clean": true, "healthy": healthy
            ]))
            if !cancel && healthy {
                let stop = try await service.nextSync()
                XCTAssertEqual(stop["stop_ids"] as? [String], [id])
                try service.acknowledge(stop, in: rt, id: id, running: false)
                let restart = try await service.nextSync()
                try service.acknowledge(restart, in: rt, id: id, running: true)
            }
            try await waitForList()
            if !cancel && healthy {
                XCTAssertEqual(model.plugins.library?.plugins.first?.version, "0.2.0")
            } else {
                XCTAssertEqual(model.plugins.library?.plugins, [old])
                XCTAssertTrue(rt.plugins.proxy.forwarding(id))
            }
            XCTAssertEqual(catalog.notice?.text, cancel || healthy ? nil : "「\(rt.config.displayName)」的新版启动检查没通过，仍为旧版本。")
            XCTAssertEqual(other.vmState, .stopped)
            XCTAssertEqual(model.runtimes.map { AccountPluginSettings.read($0.id, in: paths) }, settings)
        }
    }

    @MainActor
    func testMagpieCacheOnlyUpdateDoesNotRequireRunningEnvironment() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let id = "magpie"
        let (url, _) = try makeArchive(in: paths, id: id)
        let old = try await artifacts.addLocal(url)
        let (_, update) = try makeArchive(in: paths, version: "0.2.0", id: id)
        FixtureProtocol.handle = { _ in .init(body: update) }
        let index = try await artifacts.acceptSignedIndex(signed(payload(update, serial: 1, version: "0.2.0", id: id)))
        let approval = try XCTUnwrap(LocalReplacement(old, XCTUnwrap(index.plugins.first), appVersion: "1.0.0"))
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let current = try await manager.update(id, from: index, appVersion: "1.0.0", confirmed: approval)
        XCTAssertEqual(current.sha256, approval.sha256)
        XCTAssertFalse(manager.hasFailedInstance(current))
        let restored = try await manager.rollback(id)
        XCTAssertEqual(restored, old)
        XCTAssertEqual(restored.source, .local)
    }

    @MainActor
    func testMagpieUpdateWithoutRunningEnvironmentLeavesPreviousTreeAndIntent() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let id = "magpie"
        let (url, _) = try makeArchive(in: paths, id: id)
        let old = try await artifacts.addLocal(url)
        let (_, update) = try makeArchive(in: paths, version: "0.2.0", id: id)
        FixtureProtocol.handle = { _ in .init(body: update) }
        let index = try await artifacts.acceptSignedIndex(signed(payload(update, serial: 1, version: "0.2.0", id: id)))
        let approval = try XCTUnwrap(LocalReplacement(old, XCTUnwrap(index.plugins.first), appVersion: "1.0.0"))
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let account = try XCTUnwrap(model.runtimes.first)
        _ = try await manager.enable(id, selection: .init(accountFlag: account.id.rawValue))
        let intent = AccountPluginSettings.read(account.id, in: paths)
        let credential = try PluginSecrets(paths: paths).load(account.id, plugin: id)
        do {
            _ = try await manager.update(id, from: index, appVersion: "1.0.0", confirmed: approval)
            XCTFail("No VM was available to check the replacement")
        } catch {
            XCTAssertEqual(error as? PluginManager.UpdateFailure, .trialNeedsEnvironment)
        }
        XCTAssertEqual(account.vmState, .stopped)
        XCTAssertEqual(AccountPluginSettings.read(account.id, in: paths), intent)
        XCTAssertTrue(try PluginSecrets(paths: paths).load(account.id, plugin: id) == credential)
        let saved = try await artifacts.library()
        XCTAssertEqual(saved.plugins, [old])
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        XCTAssertFalse(try artifactExists(approval.sha256, in: paths))
    }

    @MainActor
    func testOfficialUpdatePreservesAccountIntentAndCredential() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let account = try XCTUnwrap(AccountID(Self.pluginID))
        _ = try await manager.enable(old.id, selection: .init(accountFlag: account.rawValue))
        let settings = AccountPluginSettings.read(account, in: paths)
        let secrets = PluginSecrets(paths: paths)
        let credentials = try XCTUnwrap(secrets.load(account, plugin: old.id))

        let item = try await manager.update(old.id, from: index, appVersion: "1.0.0")

        XCTAssertEqual(item.id, old.id)
        XCTAssertEqual(item.version, "0.10.0")
        XCTAssertEqual(item.name, "Hello HTTP Next")
        XCTAssertEqual(item.description, "新版示例")
        XCTAssertEqual(item.entry, "bin/hello-http-next")
        XCTAssertEqual(item.state, .installed)
        XCTAssertEqual(item.source, .official)
        XCTAssertEqual(item.sha256, index.plugins.first?.sha256)
        XCTAssertNotEqual(item.treeSHA256, old.treeSHA256)
        let saved = try await artifacts.library()
        XCTAssertEqual(saved.plugins, [item])
        XCTAssertEqual(manager.library, saved)
        XCTAssertEqual(AccountPluginSettings.read(account, in: paths), settings)
        XCTAssertTrue(try secrets.load(account, plugin: old.id) == credentials)
        XCTAssertTrue(try manager.list().first?.accounts.first?.enabled == true)
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        XCTAssertTrue(try artifactExists(item.sha256, in: paths))

        let file = paths.pluginsDir.appendingPathComponent("rollback.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        var failures: [Error] = []
        PluginManager.recoverAtLaunch(store: model.store, failures: &failures)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        let record = await manager.rollbackEntry(for: old.id)
        XCTAssertEqual(record?.previous, old)
        XCTAssertEqual(record?.replacedSHA256, item.sha256)
        let restored = try await manager.rollback(old.id, confirmed: record)
        XCTAssertEqual(restored, old)
        XCTAssertEqual(manager.library?.plugins, [old])
        XCTAssertTrue(try secrets.load(account, plugin: old.id) == credentials)
        XCTAssertEqual(AccountPluginSettings.read(account, in: paths), settings)
        XCTAssertFalse(try artifactExists(item.sha256, in: paths))
        XCTAssertTrue(try PluginRollbackStore.read(artifacts.tryLibraryLock()).entries.isEmpty)
        do {
            try await manager.rollback(old.id)
            XCTFail("A rollback must not toggle back to the failed version")
        } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .rollbackUnavailable) }
    }

    @MainActor
    func testUpdateInterruptedBetweenSidecarAndLibraryKeepsWorkingTree() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let staged: PluginLibrary.Entry
        do {
            let lease = try artifacts.tryLibraryLock()
            staged = try await artifacts.stageOfficialUpdate(replacing: old, from: index, appVersion: "1.0.0", lease: lease)
            var rollback = PluginRollbackStore()
            rollback.entries[old.id] = .init(replacedSHA256: staged.sha256, previous: old, updatedAt: old.installedAt)
            try rollback.write(lease)
            // Crash before the library rename.
        }
        var failures: [Error] = []
        PluginManager.recoverAtLaunch(store: model.store, failures: &failures)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(model.store.pluginLibrary?.plugins, [old])
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        XCTAssertFalse(try artifactExists(staged.sha256, in: paths))
        XCTAssertTrue(try PluginRollbackStore.read(artifacts.tryLibraryLock()).entries.isEmpty)
    }

    @MainActor
    func testSecondWriteFailureRestoresPreviousRollbackRecord() async throws {
        let paths = try paths()
        var artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let first = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let mid = try await first.update(old.id, from: index, appVersion: "1.0.0")
        let (_, bytes) = try makeArchive(in: paths, version: "0.11.0")
        FixtureProtocol.handle = { _ in .init(body: bytes) }
        let next = try await artifacts.acceptSignedIndex(signed(payload(bytes, serial: 3, version: "0.11.0")))
        let writer = artifacts
        artifacts.writeLibraryForTesting = { library, directory in
            let bytes = try XCTUnwrap(directory.readPrivate("rollback.json", limit: PluginLibrary.maxBytes))
            let pending = try JSONDecoder().decode(PluginRollbackStore.self, from: bytes)
            XCTAssertEqual(pending.entries[mid.id]?.previous, mid)
            XCTAssertEqual(pending.entries[mid.id]?.replacedSHA256, library.plugins.first?.sha256)
            XCTAssertEqual(try writer.readLibrary(in: directory).plugins, [mid])
            throw PluginStoreError.storeUnavailable
        }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        do {
            try await manager.update(mid.id, from: next, appVersion: "1.0.0")
            XCTFail("The library write must fail")
        } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .retainedOldVersion) }
        XCTAssertEqual(manager.library?.plugins, [mid])
        let restored = await manager.rollbackEntry(for: mid.id)
        XCTAssertEqual(restored?.previous, old)
        XCTAssertFalse(try artifactExists(XCTUnwrap(next.plugins.first).sha256, in: paths))
        XCTAssertTrue(try artifactExists(mid.sha256, in: paths))
    }

    @MainActor
    func testInvalidRollbackContentDoesNotBlockUpdate() async throws {
        for content in ["{", #"{"version":1,"entries":[]}"#, #"{"version":2,"entries":{}}"#] {
            let paths = try paths()
            let artifacts = store(paths)
            let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
            let model = try updateModel(in: paths)
            defer { model.shutdownControl() }
            let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
            let bytes = Data(content.utf8)
            try artifacts.tryLibraryLock().directory.writePrivate(bytes, to: "rollback.json")
            do {
                let current = try await manager.update(old.id, from: index, appVersion: "1.0.0")
                let record = await manager.rollbackEntry(for: old.id)
                XCTAssertEqual(record?.previous, old)
                XCTAssertEqual(record?.replacedSHA256, current.sha256)
                XCTAssertEqual(try Data(contentsOf: paths.pluginsDir.appendingPathComponent("rollback.json.invalid")), bytes)
            } catch { XCTFail("Invalid sidecar blocked update: \(content), \(error)") }
        }
    }

    @MainActor
    func testLaunchPreservesOnlyLatestInvalidRollbackFile() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, _) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let directory = paths.pluginsDir
        for content in ["{", #"{"version":2,"entries":{}}"#] {
            let bytes = Data(content.utf8)
            try artifacts.tryLibraryLock().directory.writePrivate(bytes, to: "rollback.json")
            var failures: [Error] = []
            PluginManager.recoverAtLaunch(store: model.store, failures: &failures)
            XCTAssertTrue(failures.isEmpty)
            XCTAssertEqual(model.store.pluginLibrary?.plugins, [old])
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertEqual(names.filter { $0.hasPrefix("rollback.") }, ["rollback.json.invalid"])
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("rollback.json.invalid")), bytes)
            XCTAssertTrue(try PluginRollbackStore.read(artifacts.tryLibraryLock()).entries.isEmpty)
        }
    }

    @MainActor
    func testUnreadableOrUnpreservableRollbackFileCannotBeOverwritten() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let file = paths.pluginsDir.appendingPathComponent("rollback.json")
        let backup = paths.pluginsDir.appendingPathComponent("rollback.json.invalid")
        let bytes = Data("{".utf8)
        try artifacts.tryLibraryLock().directory.writePrivate(bytes, to: "rollback.json")
        for mode in [mode_t(0o700), mode_t(0o600)] {
            XCTAssertEqual(chmod(file.path, mode), 0)
            if mode == 0o600 {
                // The bytes are now known to be invalid, but renaming over a directory fails.
                try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            }
            do {
                try await manager.update(old.id, from: index, appVersion: "1.0.0")
                XCTFail("An unpreserved sidecar cannot be overwritten")
            } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .retainedOldVersion) }
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertEqual(manager.library?.plugins, [old])
            XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        }
    }

    @MainActor
    func testInconclusiveRollbackReadSkipsSweepAndCanRetry() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let current = try await manager.update(old.id, from: index, appVersion: "1.0.0")
        let sidecar = paths.pluginsDir.appendingPathComponent("rollback.json")
        let bytes = try Data(contentsOf: sidecar)
        // Neither the shared parent nor the sidecar itself tells us the old tree is damaged.
        for (path, mode) in [(paths.pluginSHA256Dir.path, mode_t(0o755)), (sidecar.path, mode_t(0o600))] {
            defer { _ = chmod(path, mode) }
            XCTAssertEqual(chmod(path, 0o700), 0)
            let unavailable = await manager.rollbackEntry(for: old.id)
            XCTAssertNil(unavailable)
            var failures: [Error] = []
            PluginManager.recoverAtLaunch(store: model.store, failures: &failures)
            XCTAssertEqual(model.store.pluginLibrary?.plugins, [current])
            XCTAssertTrue(failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginsDir.appendingPathComponent("rollback.json.invalid").path))
            XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        }
        let recovered = await manager.rollbackEntry(for: old.id)
        XCTAssertEqual(recovered?.previous, old)
    }

    @MainActor
    func testRollbackSidecarWriteFailureRestoresLibraryAndGlobalRemovalClearsBothTrees() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let file = paths.pluginsDir.appendingPathComponent("rollback.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try await manager.update(old.id, from: index, appVersion: "1.0.0")
            XCTFail("An unwritable rollback record cannot commit an update")
        } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .retainedOldVersion) }
        let saved = try await artifacts.library()
        XCTAssertEqual(saved.plugins, [old])
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        try FileManager.default.removeItem(at: file)
        let current = try await manager.update(old.id, from: index, appVersion: "1.0.0")
        _ = try await manager.remove(old.id)
        XCTAssertTrue(try PluginRollbackStore.read(artifacts.tryLibraryLock()).entries.isEmpty)
        XCTAssertFalse(try artifactExists(current.sha256, in: paths))
        XCTAssertFalse(try artifactExists(old.sha256, in: paths))
    }

    @MainActor
    func testRollbackRefusesIncompatiblePreviousHostInterface() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts, replacementSupportsHost: true)
        let home = paths.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let activation = PluginHostActivation(paths: paths, home: home)
        let model = try updateModel(in: paths, hostActivation: activation)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let current = try await manager.update(old.id, from: index, appVersion: "1.0.0")
        _ = try await PluginTestService.seedActivation(manager, model: model, id: old.id,
                                                      selection: .init(accountFlag: Self.pluginID))
        do {
            try await manager.rollback(old.id)
            XCTFail("Must preserve the recorded host interface")
        } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .activeHostInterfaceUnavailable) }
        XCTAssertEqual(manager.library?.plugins, [current])
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
    }

    @MainActor
    func testRollbackRejectsDamagedOrMissingTreeAndStaleDigest() async throws {
        for fault in ["missing", "damaged", "mode", "stale"] {
            let paths = try paths()
            let artifacts = store(paths)
            let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
            let model = try updateModel(in: paths)
            defer { model.shutdownControl() }
            let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
            let current = try await manager.update(old.id, from: index, appVersion: "1.0.0")
            let tree = try XCTUnwrap(paths.pluginArtifact(old.sha256))
            switch fault {
            case "missing": try artifacts.discardArtifact(old, in: artifacts.tryLibraryLock().directory)
            case "mode":
                XCTAssertEqual(chmod(tree.appendingPathComponent(old.entry).path, 0o444), 0)
            case "damaged":
                let file = tree.appendingPathComponent(old.entry)
                XCTAssertEqual(chmod(file.path, 0o700), 0)
                var data = try Data(contentsOf: file)
                data[0] ^= 1
                try data.write(to: file)
                XCTAssertEqual(chmod(file.path, 0o555), 0)
            default:
                let lease = try artifacts.tryLibraryLock()
                var store = try PluginRollbackStore.read(lease)
                store.entries[old.id] = .init(replacedSHA256: old.sha256, previous: old, updatedAt: old.installedAt)
                try store.write(lease)
            }
            do {
                try await manager.rollback(old.id)
                XCTFail(fault)
            } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .rollbackUnavailable) }
            XCTAssertEqual(manager.library?.plugins, [current])
            XCTAssertTrue(try PluginRollbackStore.read(artifacts.tryLibraryLock()).entries.isEmpty)
            var failures: [Error] = []
            PluginManager.recoverAtLaunch(store: model.store, failures: &failures)
            XCTAssertTrue(failures.isEmpty)
            XCTAssertFalse(try artifactExists(old.sha256, in: paths))
        }
    }

    @MainActor
    func testRollbackRetainsOnlyImmediatePredecessorAndSurvivesBusyAccount() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let mid = try await manager.update(old.id, from: index, appVersion: "1.0.0")
        let approval = await manager.rollbackEntry(for: old.id)
        let (_, bytes) = try makeArchive(in: paths, version: "0.11.0")
        FixtureProtocol.handle = { _ in .init(body: bytes) }
        let next = try await artifacts.acceptSignedIndex(signed(payload(bytes, serial: 3, version: "0.11.0")))
        let current = try await manager.update(old.id, from: next, appVersion: "1.0.0")
        XCTAssertFalse(try artifactExists(old.sha256, in: paths))
        do {
            try await manager.rollback(old.id, confirmed: XCTUnwrap(approval))
            XCTFail("Must not reuse an earlier confirmation")
        } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .rollbackUnavailable) }
        let rt = try XCTUnwrap(model.runtimes.last)
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        do {
            try await manager.rollback(old.id)
            XCTFail("Cannot roll back during export")
        } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .accountBusy) }
        rt.finishOperation(permit)
        XCTAssertEqual(manager.library?.plugins, [current])
        XCTAssertTrue(try artifactExists(mid.sha256, in: paths))
        let restored = try await manager.rollback(old.id)
        XCTAssertEqual(restored, mid)
        XCTAssertFalse(try artifactExists(current.sha256, in: paths))
    }

    @MainActor
    func testUpdateRejectsIncompatibleInterfaceWhileHostUseIsRecorded() async throws {
        try await assertHostUpdate(replacementSupportsHost: false)
    }

    @MainActor
    func testUpdatePreservesHostUseWithCompatibleInterface() async throws {
        try await assertHostUpdate(replacementSupportsHost: true)
    }

    @MainActor
    func testHostUseRefusesStoppedEnvironmentEvenWithForce() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (entry, _) = try await officialUpdateFixture(paths, artifacts: artifacts, originalSupportsHost: true)
        let home = paths.root.appendingPathComponent("home")
        let settings = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data(#"{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:9898"},"model":"old"}"#.utf8)
        try original.write(to: settings)
        let model = try updateModel(in: paths, hostActivation: PluginHostActivation(paths: paths, home: home))
        defer { model.shutdownControl() }
        do {
            _ = try await model.plugins.use(entry.id, selection: .init(accountFlag: Self.pluginID), replacingLoopback: "*")
            XCTFail("A stopped service cannot answer a test message")
        } catch {
            XCTAssertTrue(PluginManager.errorMessage(error).contains("打开环境"))
        }
        XCTAssertTrue(try Data(contentsOf: settings) == original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginHostActivationFile.path))
    }

    @MainActor
    func testPluginUseControlErrorsPreserveHostSettings() async throws {
        let paths = try paths(in: URL(fileURLWithPath: "/private/tmp"))
        let (entry, _) = try await officialUpdateFixture(paths, artifacts: store(paths), originalSupportsHost: true)
        let home = paths.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let file = home.appendingPathComponent(".claude/settings.json")
        let model = try updateModel(in: paths, hostActivation: PluginHostActivation(paths: paths, home: home))
        defer { model.shutdownControl() }
        _ = try await PluginTestService.seedActivation(model.plugins, model: model, id: entry.id,
                                                       selection: .init(accountFlag: Self.pluginID))
        let settings = try Data(contentsOf: file)
        let record = try Data(contentsOf: paths.pluginHostActivationFile)
        let target = PluginAccountSelection(accountFlag: "hello-http-other")
        let enabled = try await model.plugins.enable(entry.id, selection: target)
        let runtime = try XCTUnwrap(model.runtime(enabled.account))
        let service = PluginTestService()
        defer { service.stop(runtime) }
        func use() async throws -> ControlResponse.Parsed {
            try await PluginTestService.command(.pluginUse(entry.id, target), socket: paths.controlSocket.path)
        }
        func check(_ reply: ControlResponse.Parsed, _ code: String, _ message: String) throws {
            XCTAssertFalse(reply.ok)
            XCTAssertEqual(reply.code, code, message)
            XCTAssertEqual(reply.error, message)
            XCTAssertTrue(try Data(contentsOf: file) == settings)
            XCTAssertTrue(try Data(contentsOf: paths.pluginHostActivationFile) == record)
        }

        runtime.activeBootNetworkOverride = .offline
        try check(await use(), "plugin_not_allowed", "此扩展需要独立网络")
        runtime.activeBootNetworkOverride = nil
        try check(await use(), "plugin_test_failed", "请先打开环境")
        try await service.start(runtime, entry: entry)
        service.respond(.init(models: #"{"data":[]}"#))
        try check(await use(), "plugin_test_failed", "扩展没有可用模型，请先检查服务配置")
        XCTAssertEqual(service.counts.0, 1)
        XCTAssertEqual(service.counts.1, 0)
        let models = #"{"data":[{"id":"claude-opus-5-6"}]}"#
        service.respond(.init(models: models, expectedProbeModel: "claude-opus-5-6", code: 503))
        try check(await use(), "plugin_test_failed", "503 · 上游返回")
        XCTAssertEqual(service.counts.1, 1)

        // Keep the control client connected while cancelling the in-flight message.
        service.respond(.init(models: models, expectedProbeModel: "claude-opus-5-6", delay: 1))
        let pending = Task { try await use() }
        let deadline = ContinuousClock.now + .seconds(2)
        while service.counts.1 == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(service.counts.1, 1)
        model.plugins.cancelUse()
        try check(await pending.value, "plugin_cancelled", "已取消测试")
    }

    @MainActor
    func testPluginUseErrorCodes() {
        typealias Failure = PluginConnectionTest.Failure
        for problem in [Failure.stopped, .offline, .inactive, .changed, .interrupted, .empty,
                        .unsupported, .noMatch, .invalidReply, .http(401, nil), .http(503, .offline)] {
            XCTAssertEqual(PluginManager.errorCode(problem).rawValue, "plugin_test_failed")
            XCTAssertEqual(PluginManager.errorMessage(problem), problem.message)
        }
        XCTAssertEqual(PluginManager.errorCode(Failure.timeout).rawValue, "timeout")
        XCTAssertEqual(PluginManager.errorMessage(Failure.timeout), "测试超时，请检查扩展和网络")
        XCTAssertEqual(PluginManager.errorCode(PluginControlError.writeFailed).rawValue, "state_write_failed")
    }

    @MainActor
    func testHostModelPreferenceBeforeAndAfterConnecting() async throws {
        let opus = "claude-opus-5-6"
        for preselected in [true, false] {
            // Keep the control socket within sockaddr_un.sun_path.
            let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString + ".noindex")
            try DataLayout.prepare(root)
            roots.append(root)
            let paths = CCHPaths(root: root)
            let (entry, _) = try await officialUpdateFixture(paths, artifacts: store(paths), originalSupportsHost: true)
            let home = root.appendingPathComponent("home")
            let file = home.appendingPathComponent(".claude/settings.json")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            func save(_ doc: [String: Any]) throws { try JSONSerialization.data(withJSONObject: doc).write(to: file) }
            func read() throws -> [String: Any] {
                try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            }
            var original: [String: Any] = ["env": ["ANTHROPIC_DEFAULT_OPUS_MODEL": "old/route"], "theme": "dark"]
            if preselected { original["model"] = opus }
            try save(original)
            let host = PluginHostActivation(paths: paths, home: home)
            let model = try updateModel(in: paths, hostActivation: host)
            defer { model.shutdownControl() }
            let selection = PluginAccountSelection(accountFlag: Self.pluginID)
            let enabled = try await model.plugins.enable(entry.id, selection: selection)
            let runtime = try XCTUnwrap(model.runtime(enabled.account))
            let service = PluginTestService()
            defer { service.stop(runtime) }
            try await service.start(runtime, entry: entry)
            service.respond(.init(models: #"{"data":[{"id":"claude-opus-5-6"},{"id":"claude-sonnet-5-6"}]}"#,
                                  expectedProbeModel: opus))
            let connection = try await model.plugins.use(entry.id, selection: selection)
            XCTAssertTrue(connection.stashedKeys.contains("ANTHROPIC_DEFAULT_OPUS_MODEL"))
            XCTAssertFalse(connection.stashedKeys.contains("model"))
            XCTAssertEqual(try read()["model"] as? String, preselected ? opus : nil)
            let env = try XCTUnwrap(read()["env"] as? [String: String])
            XCTAssertNil(env["ANTHROPIC_DEFAULT_OPUS_MODEL"])
            XCTAssertNil(env["ANTHROPIC_MODEL"])
            XCTAssertEqual(service.counts.0, 1)
            XCTAssertEqual(service.counts.1, 1)
            XCTAssertEqual(connection.modelAction, preselected ? .preserved : nil)

            var saved = try read()
            saved["model"] = opus
            try save(saved)
            let before = try Data(contentsOf: file)
            let repeatUse = try await PluginTestService.command(.pluginUse(entry.id, selection), socket: paths.controlSocket.path)
            XCTAssertTrue(repeatUse.ok, "Repeating use must accept the saved preference")
            XCTAssertTrue(try Data(contentsOf: file) == before)
            XCTAssertEqual(service.counts.0, 1)
            XCTAssertEqual(service.counts.1, 1)
            XCTAssertNil((try read()["env"] as? [String: String])?["ANTHROPIC_MODEL"])
            _ = try model.plugins.unuse()
            XCTAssertEqual(try read()["model"] as? String, opus)
            XCTAssertEqual(try read()["theme"] as? String, "dark")
            XCTAssertEqual((try read()["env"] as? [String: String])?["ANTHROPIC_DEFAULT_OPUS_MODEL"], "old/route")
        }
    }

    @MainActor
    func testHostModelSwitchTestsExactAliasOrPrefixedIDAndRefusesFallback() async throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString + ".noindex")
        try DataLayout.prepare(root)
        roots.append(root)
        let paths = CCHPaths(root: root)
        let (entry, _) = try await officialUpdateFixture(paths, artifacts: store(paths), originalSupportsHost: true)
        let home = root.appendingPathComponent("home")
        let file = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let host = PluginHostActivation(paths: paths, home: home)
        let model = try updateModel(in: paths, hostActivation: host)
        defer { model.shutdownControl() }
        let a = PluginAccountSelection(accountFlag: Self.pluginID)
        let b = PluginAccountSelection(accountFlag: "hello-http-other")
        let enabledA = try await model.plugins.enable(entry.id, selection: a)
        let enabledB = try await model.plugins.enable(entry.id, selection: b)
        let ra = try XCTUnwrap(model.runtime(enabledA.account))
        let rb = try XCTUnwrap(model.runtime(enabledB.account))
        let first = PluginTestService(), second = PluginTestService()
        defer { first.stop(ra); second.stop(rb) }
        try await first.start(ra, entry: entry)
        try await second.start(rb, entry: entry)
        func read() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        }
        func select(_ preference: String) throws {
            var doc = try read()
            doc["model"] = preference
            try JSONSerialization.data(withJSONObject: doc).write(to: file)
        }
        func use(_ selection: PluginAccountSelection) async throws -> ControlResponse.Parsed {
            try await PluginTestService.command(.pluginUse(entry.id, selection), socket: paths.controlSocket.path)
        }

        let initial = try await use(a)
        XCTAssertTrue(initial.ok)
        XCTAssertEqual(initial.modelAction, .initialized)
        XCTAssertEqual(try read()["model"] as? String, "claude-sonnet-4-6")
        XCTAssertEqual(first.counts.1, 1)
        try select("opus")
        let settings = try Data(contentsOf: file)
        let state = try Data(contentsOf: paths.pluginHostActivationFile)
        let opus = "claude-opus-5-6"
        let catalogue = #"{"data":[{"id":"claude-sonnet-5-6"},{"id":"claude-opus-5-6"},{"id":"claude-opus-6"}]}"#
        for code in [0, 400, 503] {
            second.respond(.init(models: code == 0 ? #"{"data":[{"id":"claude-opus-6"}]}"# : catalogue,
                                 expectedProbeModel: opus, code: code))
            let failed = try await use(b)
            XCTAssertFalse(failed.ok)
            if code == 0 { XCTAssertTrue(failed.error?.contains("/model") == true) }
            XCTAssertEqual(second.counts.0, 1)
            XCTAssertEqual(second.counts.1, code == 0 ? 0 : 1)
            XCTAssertTrue(try Data(contentsOf: file) == settings)
            XCTAssertTrue(try Data(contentsOf: paths.pluginHostActivationFile) == state)
        }
        second.respond(.init(models: catalogue, expectedProbeModel: opus))
        let switched = try await use(b)
        XCTAssertTrue(switched.ok)
        XCTAssertEqual(switched.modelAction, .preserved)
        XCTAssertEqual(try read()["model"] as? String, "opus")
        XCTAssertEqual(second.counts.1, 1)
        let prefixed = "gateway/claude-opus-5-6"
        try select(prefixed)
        first.respond(.init(models: #"{"data":[{"id":"claude-opus-5-6"},{"id":"gateway/claude-opus-5-6"}]}"#,
                            expectedProbeModel: prefixed))
        let back = try await use(a)
        XCTAssertTrue(back.ok)
        XCTAssertEqual(first.counts.1, 1)
        _ = try model.plugins.unuse()
        XCTAssertEqual(try read()["model"] as? String, prefixed)
    }

    @MainActor
    func testVerifiedUseAndFailedSwitchPreserveOwnerAndStash() async throws {
        // Keep the control socket within sockaddr_un.sun_path even under a long build root.
        let paths = try paths(in: URL(fileURLWithPath: "/private/tmp"))
        let artifacts = store(paths)
        let (entry, _) = try await officialUpdateFixture(paths, artifacts: artifacts, originalSupportsHost: true)
        let home = paths.root.appendingPathComponent("home")
        let file = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data(#"{"env":{"ANTHROPIC_MODEL":"old","ANTHROPIC_API_KEY":"example"},"model":"claude-sonnet-4-6"}"#.utf8)
        try original.write(to: file)
        let host = PluginHostActivation(paths: paths, home: home)
        let model = try updateModel(in: paths, hostActivation: host)
        defer { model.shutdownControl() }
        let manager = model.plugins
        let a = PluginAccountSelection(accountFlag: Self.pluginID)
        let b = PluginAccountSelection(accountFlag: "hello-http-other")
        let ra = try XCTUnwrap(model.runtime(XCTUnwrap(AccountID(Self.pluginID))))
        let rb = try XCTUnwrap(model.runtime(XCTUnwrap(AccountID("hello-http-other"))))
        let first = PluginTestService(), second = PluginTestService()
        defer { first.stop(ra); second.stop(rb) }
        _ = try await manager.enable(entry.id, selection: a)
        _ = try await manager.enable(entry.id, selection: b)
        try await first.start(ra, entry: entry)
        try await second.start(rb, entry: entry)
        rb.setNetConnectedForTesting(false)
        do {
            _ = try await manager.use(entry.id, selection: b)
            XCTFail("offline test was admitted")
        } catch { XCTAssertTrue(PluginManager.errorMessage(error).contains("联网")) }
        rb.setNetConnectedForTesting(true)
        XCTAssertEqual(second.counts.0, 0)
        XCTAssertEqual(second.counts.1, 0)
        typealias Reply = PluginTestService.Reply
        for reply in [Reply(models: #"{"data":[]}"#), Reply(listCode: 404),
                      Reply(models: #"{"data":[{"id":"other"}]}"#),
                      Reply(models: #"{"error":{},"data":[{"id":"claude-sonnet-4-6"}]}"#)] {
            second.respond(reply)
            do {
                _ = try await manager.use(entry.id, selection: b)
                XCTFail("unusable list accepted")
            } catch {}
            XCTAssertEqual(second.counts.0, 1)
            XCTAssertEqual(second.counts.1, 0)
            XCTAssertTrue(try Data(contentsOf: file) == original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginHostActivationFile.path))
        }
        // No guest login or profile. Brief contention while the answer arrives must
        // wait for the lease, never send a second message.
        first.respond(Reply(delay: 0.3))
        let activation = Task { try await manager.use(entry.id, selection: a) }
        let readyBy = ContinuousClock.now + .seconds(3)
        while first.counts.1 == 0 && ContinuousClock.now < readyBy { try await Task.sleep(for: .milliseconds(5)) }
        do {
            let lease = try artifacts.tryLibraryLock()
            defer { withExtendedLifetime(lease) {} }
            try await Task.sleep(for: .milliseconds(450))
        }
        _ = try await activation.value
        XCTAssertEqual(first.counts.1, 1)
        let applied = try Data(contentsOf: file)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: applied) as? [String: Any])
        XCTAssertNil((doc["env"] as? [String: String])?["ANTHROPIC_MODEL"])
        XCTAssertEqual(doc["model"] as? String, "claude-sonnet-4-6")
        let saved = try Data(contentsOf: paths.pluginHostActivationFile)
        func unchanged() throws {
            XCTAssertTrue(try Data(contentsOf: file) == applied)
            XCTAssertTrue(try Data(contentsOf: paths.pluginHostActivationFile) == saved)
            XCTAssertTrue(ra.plugins.proxy.forwarding(entry.id))
        }
        let answer = PluginTestService.answer
        let failures = [Reply(rejectTools: true), Reply(answer: ""), Reply(answer: String(answer.dropLast(10))),
                        Reply(answer: answer.replacingOccurrences(of: #""text":"1""#, with: #""text":"""#)),
                        Reply(answer: answer + "event: error\ndata: {\"type\":\"error\"}\n\n")]
            + [401, 402, 403, 429, 503].map { Reply(code: $0) }
        for reply in failures {
            second.respond(reply)
            do {
                _ = try await manager.use(entry.id, selection: b)
                XCTFail("bad reply accepted")
            } catch {
                if reply.rejectTools { XCTAssertTrue(PluginManager.errorMessage(error).contains("400")) }
                if reply.code == 503 { XCTAssertTrue(PluginManager.errorMessage(error).contains("上游")) }
            }
            XCTAssertEqual(second.counts.1, 1)
            try unchanged()
        }
        for action in ["duplicate", "cli", "switch", "cancel", "node", "instance", "manual", "package", "shutdown"] {
            second.respond(Reply(delay: 0.2))
            let pending = Task { try await manager.use(entry.id, selection: b) }
            let deadline = ContinuousClock.now + .seconds(3)
            while second.counts.1 == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(second.counts.1, 1, action)
            switch action {
            case "duplicate":
                do {
                    _ = try await manager.use(entry.id, selection: b)
                    XCTFail("duplicate accepted")
                } catch {}
                pending.cancel()
            case "cli":
                let response = try await PluginTestService.command(.pluginUse(entry.id, b), socket: paths.controlSocket.path)
                XCTAssertEqual(response.code, PluginControlError.busy.rawValue)
                manager.cancelUse()
            case "switch":
                _ = try await manager.use(entry.id, selection: a)
                XCTAssertEqual(first.counts.1, 1)
            case "cancel": manager.cancelUse()
            case "node": rb.plugins.networkChanged(generation: rb.netGate.advance())
            case "instance":
                rb.plugins.proxy.setGuests([:])
                rb.plugins.proxy.setGuests([entry.id: .init(bootID: String(repeating: "a", count: 32),
                                                           instanceID: String(repeating: "b", count: 32), generation: 1)])
            case "package":
                let permit = try XCTUnwrap(rb.beginPluginEdit(entry.id))
                rb.finishPluginEdit(permit)
            case "manual": try applied.write(to: file, options: .atomic)
            default: rb.vmState = .stopped
            }
            if case .success = await pending.result { XCTFail(action) }
            XCTAssertEqual(second.counts.1, 1, action)
            try unchanged()
        }
        _ = try manager.unuse()
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: original) as? NSDictionary)
    }

    @MainActor
    func testHostUseStashesModelSettingsUntilDisableOrRemove() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (entry, _) = try await officialUpdateFixture(paths, artifacts: artifacts, originalSupportsHost: true)
        let home = paths.root.appendingPathComponent("home")
        let settingsURL = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original: [String: Any] = [
            "env": ["ANTHROPIC_BASE_URL": "https://example.invalid/gateway", "ANTHROPIC_DEFAULT_OPUS_MODEL": "gateway/claude-opus"],
            "modelPicker": ["options": [["model": "gateway/claude-opus", "label": "Gateway Opus"]]],
        ]
        try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: original), to: settingsURL, mode: 0o600)
        let model = try updateModel(in: paths, hostActivation: PluginHostActivation(paths: paths, home: home))
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let selection = PluginAccountSelection(accountFlag: Self.pluginID)
        func settings() throws -> NSDictionary? {
            try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? NSDictionary
        }

        let seed0 = try await PluginTestService.seedActivation(manager, model: model, id: entry.id, selection: selection)
        XCTAssertEqual(seed0.stashedKeys, ["ANTHROPIC_DEFAULT_OPUS_MODEL", "modelPicker"])
        XCTAssertNil(try settings()?["modelPicker"])
        let disabled = try await manager.disable(entry.id, selection: selection)
        XCTAssertEqual(PluginRowSpec.disconnectionFeedback(disabled.hostRestore), "已断开接入，原设置已恢复")
        XCTAssertEqual(try settings(), original as NSDictionary)

        let seed1 = try await PluginTestService.seedActivation(manager, model: model, id: entry.id, selection: selection)
        XCTAssertEqual(seed1.stashedKeys, ["ANTHROPIC_DEFAULT_OPUS_MODEL", "modelPicker"])
        let applied = try Data(contentsOf: settingsURL)
        let stateURL = paths.pluginHostActivationFile
        let state = try Data(contentsOf: stateURL)
        var partial = try XCTUnwrap(JSONSerialization.jsonObject(with: applied) as? [String: Any])
        var env = try XCTUnwrap(partial["env"] as? [String: Any])
        env[PluginHostActivation.Key.baseURL.rawValue] = "https://example.invalid/edited"
        partial["env"] = env
        let edited = try JSONSerialization.data(withJSONObject: partial)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: state) as? [String: Any])
        record["token_version"] = 2
        let mismatched = try JSONSerialization.data(withJSONObject: record)
        for (hostBytes, stateBytes) in [(edited, state), (Data("{".utf8), state), (applied, mismatched)] {
            try FileOps.writeAtomically(hostBytes, to: settingsURL, mode: 0o600)
            try FileOps.writeAtomically(stateBytes, to: stateURL, mode: 0o600)
            do {
                _ = try await manager.disable(entry.id, selection: selection)
                XCTFail("Disable reported success after host restore was refused")
            } catch {
                XCTAssertEqual(PluginManager.errorCode(error), .writeFailed)
                XCTAssertTrue(PluginManager.errorMessage(error).contains("原设置未恢复"))
            }
            XCTAssertEqual(try Data(contentsOf: settingsURL), hostBytes)
            XCTAssertEqual(try Data(contentsOf: stateURL), stateBytes)
        }
        let account = try XCTUnwrap(AccountID(Self.pluginID))
        guard case .available(let pluginSettings) = AccountPluginSettings.read(account, in: paths) else {
            return XCTFail("Missing account extension settings")
        }
        XCTAssertEqual(pluginSettings.plugins[entry.id]?.enabled, false)
        try FileOps.writeAtomically(state, to: stateURL, mode: 0o600)
        let retried = try await manager.disable(entry.id, selection: selection)
        XCTAssertEqual(PluginRowSpec.disconnectionFeedback(retried.hostRestore), "已断开接入，原设置已恢复")
        XCTAssertEqual(try settings(), original as NSDictionary)

        for external: Data? in [Data(#"{"env":{},"editor":true}"#.utf8), nil] {
            _ = try await PluginTestService.seedActivation(manager, model: model, id: entry.id, selection: selection)
            if let external { try FileOps.writeAtomically(external, to: settingsURL, mode: 0o600) }
            else { try FileManager.default.removeItem(at: settingsURL) }
            let detached = try await manager.disable(entry.id, selection: selection)
            XCTAssertEqual(PluginRowSpec.disconnectionFeedback(detached.hostRestore), "已断开接入，保留手动修改")
            if external != nil {
                var expected = original
                expected["env"] = ["ANTHROPIC_DEFAULT_OPUS_MODEL": "gateway/claude-opus"]
                expected["editor"] = true
                XCTAssertEqual(try settings(), expected as NSDictionary)
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: settingsURL.path))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
        }

        try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: original), to: settingsURL, mode: 0o600)
        let seed2 = try await PluginTestService.seedActivation(manager, model: model, id: entry.id, selection: selection)
        XCTAssertEqual(seed2.stashedKeys, ["ANTHROPIC_DEFAULT_OPUS_MODEL", "modelPicker"])
        _ = try await manager.remove(entry.id)
        XCTAssertEqual(try settings(), original as NSDictionary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginHostActivationFile.path))
    }

    @MainActor
    private func assertHostUpdate(replacementSupportsHost: Bool) async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts, originalSupportsHost: true,
                                                           replacementSupportsHost: replacementSupportsHost)
        let home = paths.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let activation = PluginHostActivation(paths: paths, home: home)
        let model = try updateModel(in: paths, hostActivation: activation)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let account = try XCTUnwrap(AccountID(Self.pluginID))
        let selection = PluginAccountSelection(accountFlag: account.rawValue)
        _ = try await PluginTestService.seedActivation(manager, model: model, id: old.id, selection: selection)
        let settingsURL = home.appendingPathComponent(".claude/settings.json")
        let settings = try Data(contentsOf: settingsURL)
        let activationRecord = try Data(contentsOf: paths.pluginHostActivationFile)
        let proposed = try XCTUnwrap(index.plugins.first)
        let before = try XCTUnwrap(manager.list().first?.accounts.first { $0.account == account })
        XCTAssertEqual(before.ownership, .verified)
        XCTAssertFalse(before.active)

        if replacementSupportsHost {
            let item = try await manager.update(old.id, from: index, appVersion: "1.0.0")
            XCTAssertEqual(item.sha256, proposed.sha256)
            XCTAssertEqual(manager.library?.plugins, [item])
            XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        } else {
            do {
                _ = try await manager.update(old.id, from: index, appVersion: "1.0.0")
                return XCTFail("An incompatible update must preserve the active version")
            } catch {
                XCTAssertEqual(error as? PluginManager.UpdateFailure, .activeHostInterfaceUnavailable)
            }
            let saved = try await artifacts.library()
            XCTAssertEqual(saved.plugins, [old])
            XCTAssertEqual(manager.library, saved)
            XCTAssertTrue(try artifactExists(old.sha256, in: paths))
            XCTAssertFalse(try artifactExists(proposed.sha256, in: paths))
        }

        XCTAssertEqual(try Data(contentsOf: settingsURL), settings)
        XCTAssertEqual(try Data(contentsOf: paths.pluginHostActivationFile), activationRecord)
        let after = try XCTUnwrap(manager.list().first?.accounts.first { $0.account == account })
        XCTAssertEqual(after.ownership, .verified)
        XCTAssertFalse(after.active)
        if !replacementSupportsHost {
            // The same verified archive can be installed after the user takes it out of host use.
            _ = try manager.unuse()
            let item = try await manager.update(old.id, from: index, appVersion: "1.0.0")
            XCTAssertEqual(item.sha256, proposed.sha256)
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginHostActivationFile.path))
            do {
                _ = try await manager.use(old.id, selection: selection)
                XCTFail("Incompatible replacement accepted")
            } catch {
                XCTAssertEqual(error as? PluginControlError, .hostInterfaceUnavailable)
            }
        }
    }

    @MainActor
    func testUpdateVerificationFailureKeepsOldLibraryAndArtifact() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let proposed = try XCTUnwrap(index.plugins.first)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let library = try Data(contentsOf: paths.pluginLibraryFile)

        FixtureProtocol.handle = { _ in .init(status: 503, body: Data()) }
        await assertFailure(.invalidDownload) {
            _ = try await manager.update(old.id, from: index, appVersion: "1.0.0")
        }
        FixtureProtocol.handle = { _ in .init(body: Data(repeating: 1, count: proposed.size)) }
        await assertFailure(.pluginInvalid) {
            _ = try await manager.update(old.id, from: index, appVersion: "1.0.0")
        }
        XCTAssertEqual(try Data(contentsOf: paths.pluginLibraryFile), library)
        XCTAssertEqual(manager.library?.plugins, [old])
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        XCTAssertFalse(try artifactExists(proposed.sha256, in: paths))
    }

    #if DEBUG
    @MainActor
    func testSharedServiceUpdatePreservesInstallScope() async throws {
        for imported in [false, true] {
            for count in 1...2 {
                for running in [false, true] {
                    try await checkSharedUpdate(imported: imported, count: count, running: running)
                }
            }
        }
    }

    @MainActor
    private func checkSharedUpdate(imported: Bool, count: Int, running: Bool) async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts, local: imported)
        let target = try XCTUnwrap(index.plugins.first)
        let approval = LocalReplacement(old, target, appVersion: "1.0.0")
        XCTAssertEqual(approval != nil, imported)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let accounts = model.runtimes
        XCTAssertEqual(accounts.count, 2)
        for account in accounts.prefix(count) {
            _ = try await manager.enable(old.id, selection: .init(accountFlag: account.id.rawValue))
        }
        let settings = accounts.map { AccountPluginSettings.read($0.id, in: paths) }
        let first = try XCTUnwrap(accounts.first)
        let service = PluginTestService()
        defer { if running { service.stop(first) } }
        if running { try await service.start(first, entry: old) }
        XCTAssertEqual(model.extensionsCatalog.isRunning(old.id), running)
        let update = Task { @MainActor in
            try await manager.update(old.id, from: index, appVersion: "1.0.0", confirmed: approval, stopTimeout: .seconds(4))
        }
        defer { update.cancel() }
        if running {
            let stop = try await service.nextSync()
            XCTAssertEqual(stop["stop_ids"] as? [String], [old.id])
            try service.acknowledge(stop, in: first, id: old.id, running: false)
        }
        let item = try await update.value
        if running {
            let restart = try await service.nextSync()
            XCTAssertEqual((restart["plugins"] as? [[String: Any]])?.first?["version"] as? String, target.version)
            try service.acknowledge(restart, in: first, id: old.id, running: true)
        }
        XCTAssertEqual(manager.library?.plugins, [item])
        XCTAssertEqual(item.version, target.version)
        XCTAssertEqual(accounts.map { AccountPluginSettings.read($0.id, in: paths) }, settings)
        XCTAssertEqual(accounts.last?.vmState, .stopped)
    }

    @MainActor
    func testReviewCancelWhileStoppingRestoresOldService() async throws {
        for restored in [true, false] {
            let paths = try paths()
            let artifacts = store(paths)
            let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts, originalSupportsHost: true,
                                                               replacementSupportsHost: true)
            let home = paths.root.appendingPathComponent("home")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            let host = PluginHostActivation(paths: paths, home: home)
            let model = try updateModel(in: paths, hostActivation: host)
            defer { model.shutdownControl() }
            let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
            let accounts = model.runtimes.sorted { $0.id < $1.id }
            let first = try XCTUnwrap(accounts.first)
            let second = try XCTUnwrap(accounts.last)
            _ = try await PluginTestService.seedActivation(manager, model: model, id: old.id,
                                                            selection: .init(accountFlag: first.id.rawValue))
            _ = try await manager.enable(old.id, selection: .init(accountFlag: second.id.rawValue))
            let secret = try XCTUnwrap(PluginSecrets(paths: paths).load(first.id, plugin: old.id))
            let files = [paths.pluginLibraryFile, paths.pluginHostActivationFile, home.appendingPathComponent(".claude/settings.json"),
                         paths.accountPluginsFile(first.id), paths.accountPluginsFile(second.id)]
            let original = try files.map { try Data(contentsOf: $0) }
            let a = PluginTestService(), b = PluginTestService()
            defer { a.stop(first); b.stop(second) }
            try await a.start(first, entry: old)
            try await b.start(second, entry: old)
            let job = Task { @MainActor in
                try await manager.update(old.id, from: index, appVersion: "1.0.0", stopTimeout: .seconds(4))
            }
            defer { job.cancel() }
            let stop = try await a.nextSync()
            XCTAssertEqual(stop["stop_ids"] as? [String], [old.id])
            try a.acknowledge(stop, in: first, id: old.id, running: false)
            let pending = try await b.nextSync()
            XCTAssertEqual(pending["stop_ids"] as? [String], [old.id])
            XCTAssertFalse(first.plugins.proxy.forwarding(old.id))
            job.cancel()
            let restore = try await a.nextSync()
            let retry = try await b.nextSync()
            XCTAssertFalse(second.plugins.proxy.forwarding(old.id))
            for sync in [restore, retry] {
                XCTAssertEqual((sync["plugins"] as? [[String: Any]])?.first?["version"] as? String, old.version)
            }
            try a.acknowledge(restore, in: first, id: old.id, running: true)
            if restored { try b.acknowledge(retry, in: second, id: old.id, running: true) }
            do {
                _ = try await job.value
                XCTFail("Cancelled update committed")
            } catch {
                if restored { XCTAssertTrue(error is CancellationError, "\(error)") }
                else { XCTAssertEqual(error as? PluginManager.UpdateFailure, .cancelledUnconfirmed) }
            }
            XCTAssertTrue(try files.map { try Data(contentsOf: $0) } == original)
            XCTAssertTrue(try PluginSecrets(paths: paths).load(first.id, plugin: old.id) == secret)
            XCTAssertTrue(try artifactExists(old.sha256, in: paths))
            XCTAssertFalse(try artifactExists(XCTUnwrap(index.plugins.first).sha256, in: paths))
            let proxy = first.plugins.proxy
            let probe = PluginConnectionTest(credential: secret, proxy: proxy,
                                             revision: try XCTUnwrap(proxy.revision(for: secret)))
            let name = try PluginConnectionTest.chooseModel(await probe.request(deadline: .now + .seconds(3)))
            try PluginConnectionTest.verifyAnswer(await probe.request(model: name, deadline: .now + .seconds(3)))
        }
    }

    @MainActor
    func testCancelledUpdateOnlyWaitsForEnabledServicesAndWarnsIfUnconfirmed() async throws {
        for restored in [true, false] {
            let paths = try paths()
            let artifacts = store(paths)
            let (old, _) = try await officialUpdateFixture(paths, artifacts: artifacts, originalSupportsHost: true)
            let model = try updateModel(in: paths)
            defer { model.shutdownControl() }
            model.plugins = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
            let catalog = ExtensionsCatalog(model: model)
            let accounts = model.runtimes.sorted { $0.id < $1.id }
            let first = try XCTUnwrap(accounts.first)
            let second = try XCTUnwrap(accounts.last)
            for rt in accounts {
                _ = try await model.plugins.enable(old.id, selection: .init(accountFlag: rt.id.rawValue))
            }
            let a = PluginTestService(), b = PluginTestService()
            defer { a.stop(first); b.stop(second) }
            try await a.start(first, entry: old)
            try await b.start(second, entry: old)
            let disable = Task { @MainActor in
                try await model.plugins.disable(old.id, selection: .init(accountFlag: first.id.rawValue))
            }
            defer { disable.cancel() }
            let stop = try await a.nextSync()
            try a.acknowledge(stop, in: first, id: old.id, running: false)
            _ = try await disable.value
            let disabled = try await a.nextSync()
            try a.acknowledge(disabled, in: first, id: old.id, running: false)
            XCTAssertFalse(first.plugins.proxy.forwarding(old.id))

            model.sheet = .extensions
            catalog.update(old.id)
            defer { catalog.cancelDownload(old.id) }
            XCTAssertNotNil(catalog.updating[old.id])
            // Even the disabled service needs a stop proof before replacing its files.
            let proof = try await a.nextSync()
            XCTAssertEqual(proof["stop_ids"] as? [String], [old.id])
            try a.acknowledge(proof, in: first, id: old.id, running: false)
            let pending = try await b.nextSync()
            XCTAssertEqual(pending["stop_ids"] as? [String], [old.id])
            catalog.cancelDownload(old.id)
            XCTAssertEqual(catalog.updating[old.id], .cancelling(waitingForTrial: false))
            let idle = try await a.nextSync()
            XCTAssertTrue(try XCTUnwrap(idle["plugins"] as? [[String: Any]]).isEmpty)
            let retry = try await b.nextSync()
            XCTAssertEqual((retry["plugins"] as? [[String: Any]])?.first?["version"] as? String, old.version)
            if restored { try b.acknowledge(retry, in: second, id: old.id, running: true) }
            let deadline = ContinuousClock.now + .seconds(4)
            while catalog.updating[old.id] != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(catalog.updating[old.id])
            XCTAssertFalse(first.plugins.proxy.forwarding(old.id))
            XCTAssertEqual(second.plugins.proxy.forwarding(old.id), restored)
            XCTAssertEqual(model.plugins.library?.plugins, [old])
            if restored {
                XCTAssertNil(catalog.notice)
            } else {
                let notice = try XCTUnwrap(catalog.notice)
                XCTAssertEqual(notice.color, Palette.amber)
                XCTAssertEqual(notice.text, "更新已取消，尚未确认旧版恢复，请检查扩展状态。")
            }
        }
    }

    @MainActor
    func testUpgradeEntryPreviouslyStartedServiceStillNeedsStopProof() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts, originalSupportsHost: true)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let first = try XCTUnwrap(model.runtimes.first)
        let other = try XCTUnwrap(model.runtimes.last)
        for rt in [first, other] {
            _ = try await manager.enable(old.id, selection: .init(accountFlag: rt.id.rawValue))
        }
        let service = PluginTestService()
        defer { service.stop(first) }
        try await service.start(first, entry: old)
        for enabled in [false, nil] as [Bool?] {
            var settings = AccountPluginSettings()
            settings.plugins[old.id] = enabled.map { .init(enabled: $0) }
            try settings.write(first.id, in: paths)
            do {
                try await manager.update(old.id, from: index, appVersion: "1.0.0", stopTimeout: .milliseconds(40))
                return XCTFail("Old process may still be running after disabled or removed intent")
            } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .retainedOldVersion) }
            XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        }
    }

    @MainActor
    func testUpdateStopTimeoutDiscardsStagedArtifactAndReleasesPermits() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let proposed = try XCTUnwrap(index.plugins.first)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let account = try XCTUnwrap(AccountID(Self.pluginID))
        _ = try await manager.enable(old.id, selection: .init(accountFlag: account.rawValue))
        let runtime = try XCTUnwrap(model.runtime(account))
        runtime.applyUIPreviewState(mode: .fixedNode, claude: nil)
        let library = try Data(contentsOf: paths.pluginLibraryFile)

        do {
            try await manager.update(old.id, from: index, appVersion: "1.0.0", stopTimeout: .milliseconds(50))
            XCTFail("An enabled account with no guest stop proof cannot update")
        } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .retainedOldVersion) }

        XCTAssertEqual(try Data(contentsOf: paths.pluginLibraryFile), library)
        XCTAssertEqual(manager.library?.plugins, [old])
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        XCTAssertFalse(try artifactExists(proposed.sha256, in: paths))
        let permit = try XCTUnwrap(runtime.beginPluginEdit(old.id))
        runtime.finishPluginEdit(permit)
    }
    #endif

    @MainActor
    func testUpdateBusyAccountReleasesEarlierPermitAndKeepsOldVersion() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let first = try XCTUnwrap(model.runtimes.min { $0.id < $1.id })
        let last = try XCTUnwrap(model.runtimes.max { $0.id < $1.id })
        XCTAssertNotEqual(first.id, last.id)
        let busy = try XCTUnwrap(last.beginOperation(.exportBackup))
        defer { last.finishOperation(busy) }

        do {
            try await manager.update(old.id, from: index, appVersion: "1.0.0")
            XCTFail("An account with an export permit cannot be updated")
        } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .accountBusy) }

        XCTAssertEqual(manager.library?.plugins, [old])
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        XCTAssertFalse(try artifactExists(XCTUnwrap(index.plugins.first).sha256, in: paths))
        XCTAssertEqual(last.operation, busy)
        let permit = try XCTUnwrap(first.beginPluginEdit(old.id))
        first.finishPluginEdit(permit)
    }

    @MainActor
    func testUpdateLibraryWriteFailureKeepsOldVersion() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let library = try Data(contentsOf: paths.pluginLibraryFile)
        defer { _ = chmod(paths.pluginsDir.path, 0o700) }

        do {
            try await manager.update(old.id, from: index, appVersion: "1.0.0") {
                XCTAssertEqual(chmod(paths.pluginsDir.path, 0o500), 0)
            }
            XCTFail("An unwritable library cannot commit an update")
        } catch { XCTAssertEqual(error as? PluginManager.UpdateFailure, .retainedOldVersion) }

        XCTAssertEqual(try Data(contentsOf: paths.pluginLibraryFile), library)
        XCTAssertEqual(manager.library?.plugins, [old])
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        XCTAssertFalse(try artifactExists(XCTUnwrap(index.plugins.first).sha256, in: paths))
    }

    @MainActor
    func testLaunchClearsOnlyUnreferencedArtifactDirectories() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts)
        let accountStore = AccountStore(paths: paths, secrets: MemorySecretStore())
        try accountStore.prepareDirectories()
        func recover(_ expected: PluginLibrary.Entry) {
            var failures: [Error] = []
            PluginManager.recoverAtLaunch(store: accountStore, failures: &failures)
            XCTAssertTrue(failures.isEmpty)
            XCTAssertEqual(accountStore.pluginLibrary?.plugins, [expected])
        }
        func leaveBothArtifacts(commit: Bool) async throws -> PluginLibrary.Entry {
            let lease = try artifacts.tryLibraryLock()
            let item = try await artifacts.stageOfficialUpdate(replacing: old, from: index,
                                                                appVersion: "1.0.0", lease: lease)
            var library = try artifacts.readLibrary(in: lease.directory)
            XCTAssertEqual(library.plugins, [old])
            if commit {
                library.plugins = [item]
                try artifacts.writeLibrary(library, in: lease.directory)
            }
            return item
        }

        let alias = try XCTUnwrap(paths.pluginArtifact(String(repeating: "f", count: 64)))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: XCTUnwrap(paths.pluginArtifact(old.sha256)))
        let other = paths.pluginSHA256Dir.appendingPathComponent("unrecognized")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let staged = try await leaveBothArtifacts(commit: false)
        XCTAssertTrue(try artifactExists(staged.sha256, in: paths))
        recover(old)
        XCTAssertFalse(try artifactExists(staged.sha256, in: paths))
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path))

        let committed = try await leaveBothArtifacts(commit: true)
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        recover(committed)
        XCTAssertFalse(try artifactExists(old.sha256, in: paths))
        XCTAssertTrue(try artifactExists(committed.sha256, in: paths))
    }

    @MainActor
    func testUpdateRequiresNewerOfficialArtifactAndCompatibleApp() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts, minAppVersion: "1.10.0")
        let entry = try XCTUnwrap(index.plugins.first)
        XCTAssertTrue(entry.canUpdate(old, appVersion: "1.10.0"))
        var removing = old
        removing.state = .removing
        XCTAssertFalse(entry.canUpdate(removing, appVersion: "1.10.0"))
        let manifest = try PluginArtifactStore.manifest(for: old, in: paths)
        let local = PluginLibrary.Entry(manifest: manifest, sha256: old.sha256, treeSHA256: old.treeSHA256,
                                       source: .local, now: Self.fixedNow)
        XCTAssertFalse(entry.canUpdate(local, appVersion: "1.10.0"))
        XCTAssertNil(LocalReplacement(local, entry, appVersion: "1.9.9"))
        let sameHash = PluginLibrary.Entry(manifest: manifest, sha256: entry.sha256, treeSHA256: old.treeSHA256,
                                          source: .official, now: Self.fixedNow)
        XCTAssertFalse(entry.canUpdate(sameHash, appVersion: "1.10.0"))
        func candidate(version: String) throws -> PluginIndex.Entry {
            let bytes = Data("different archive".utf8)
            let signedIndex = try signed(payload(bytes, serial: 3, version: version))
            return try XCTUnwrap(PluginIndex.verify(signedIndex, keys: [signingKey.publicKey], now: Self.fixedNow).plugins.first)
        }
        XCTAssertFalse(try candidate(version: "0.2.0").canUpdate(old, appVersion: "1.10.0"))
        XCTAssertFalse(try candidate(version: "0.1.0").canUpdate(old, appVersion: "1.10.0"))

        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        FixtureProtocol.handle = { _ in
            XCTFail("Incompatible extensions must never be downloaded")
            return .init(status: 503, body: Data())
        }
        await assertFailure(.appUpdateRequired) {
            _ = try await manager.update(old.id, from: index, appVersion: "1.9.9")
        }
        _ = try await artifacts.acceptSignedIndex(signed(payload(Data([1]), serial: 3)))
        await assertFailure(.indexUpdated) {
            _ = try await manager.update(old.id, from: index, appVersion: "1.10.0")
        }
        XCTAssertEqual(manager.library?.plugins, [old])
        XCTAssertFalse(try artifactExists(entry.sha256, in: paths))
    }

    @MainActor
    func testSameArchiveShowsSameUpdateForFileAndCatalogInstalls() async throws {
        let first = try paths()
        let (url, bytes) = try makeArchive(in: first, version: "0.2.0")
        let artifacts = store(first)
        let index = try await artifacts.acceptSignedIndex(signed(payload(bytes, serial: 1, version: "0.2.0")))
        FixtureProtocol.handle = { _ in .init(body: bytes) }
        let official = try await artifacts.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        let imported = try await store(paths()).addLocal(url)
        XCTAssertEqual(imported.sha256, official.sha256)
        XCTAssertEqual(imported.treeSHA256, official.treeSHA256)
        XCTAssertEqual(official.source, .official)
        XCTAssertEqual(imported.source, .local)

        let model = try updateModel(in: first)
        defer { model.shutdownControl() }
        for (version, newer) in [("0.1.0", false), ("0.2.0", false), ("0.10.0", true)] {
            let raw = try signed(payload(Data([4]), serial: 2, version: version))
            let next = try PluginIndex.verify(raw, keys: [signingKey.publicKey], now: Self.fixedNow)
            model.plugins.didAcceptIndex(next)
            let catalog = ExtensionsCatalog(model: model)
            catalog.artifactsOverride = artifacts
            for item in [official, imported] {
                model.store.pluginLibrary?.plugins = [item]
                XCTAssertEqual(catalog.hasKnownUpdate(item.id), newer)
                XCTAssertEqual(catalog.replacement(for: item) != nil, newer && item.source == .local)
                let spec = ExtensionsSheetSpec.derive(
                    listing: .loaded([.init(id: item.id, name: item.name, version: version, description: nil)]),
                    library: ExtensionsCatalog.installedItems(model.store.pluginLibrary),
                    updateVersions: catalog.updateVersions)
                let row = try XCTUnwrap(spec.rows.first)
                XCTAssertNil(row.badge)
                XCTAssertEqual(row.actionTitle, newer ? "更新…" : "移除")
                XCTAssertEqual(row.detail, newer ? "版本 0.2.0 → 0.10.0" : "版本 0.2.0")
                XCTAssertEqual(row.secondaryActionTitle, newer ? "移除" : nil)
            }
        }
    }

    @MainActor
    func testUpgradeEntryLocalReplacementBindsBothArtifacts() async throws {
        let paths = try paths()
        let artifacts = store(paths)
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts, local: true)
        let target = try XCTUnwrap(index.plugins.first)
        let model = try updateModel(in: paths)
        defer { model.shutdownControl() }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let bytes = try Data(contentsOf: paths.pluginLibraryFile)
        XCTAssertFalse(manager.isRunning(old.id))
        let catalog = model.extensionsCatalog
        catalog.artifactsOverride = artifacts
        XCTAssertFalse(catalog.hasKnownUpdate(old.id))
        model.plugins.didAcceptIndex(index)
        XCTAssertTrue(catalog.hasKnownUpdate(old.id))
        XCTAssertFalse(target.canUpdate(old, appVersion: "1.0.0"))
        await assertFailure(.alreadyInstalled) {
            try await manager.update(old.id, from: index, appVersion: "1.0.0")
        }
        let approval = try XCTUnwrap(LocalReplacement(old, target, appVersion: "1.0.0"))
        for version in ["0.1.0", old.version, target.version] {
            let raw = try signed(payload(Data([4]), serial: 3, version: version))
            let candidate = try XCTUnwrap(PluginIndex.verify(raw, keys: [signingKey.publicKey], now: Self.fixedNow).plugins.first)
            let other = LocalReplacement(old, candidate, appVersion: "1.0.0")
            if version != target.version { XCTAssertNil(other); continue }
            let wrong = try XCTUnwrap(other)
            await assertFailure(.indexUpdated) {
                try await manager.update(old.id, from: index, appVersion: "1.0.0", confirmed: wrong)
            }
        }
        XCTAssertTrue(try Data(contentsOf: paths.pluginLibraryFile) == bytes)
        for field in ["sha256", "tree_sha256", "version", "state", "source"] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            var entries = try XCTUnwrap(object["plugins"] as? [[String: Any]])
            entries[0][field] = ["version": "0.1.0", "state": "removing", "source": "official"][field]
                ?? String(repeating: "c", count: 64)
            object["plugins"] = entries
            try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: object), to: paths.pluginLibraryFile, mode: 0o600)
            await assertFailure(.indexUpdated) {
                try await manager.update(old.id, from: index, appVersion: "1.0.0", confirmed: approval)
            }
            manager.cancelRecovery()
            XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        }
        try FileOps.writeAtomically(bytes, to: paths.pluginLibraryFile, mode: 0o600)
        _ = try await artifacts.acceptSignedIndex(signed(payload(Data([1]), serial: 3)))
        await assertFailure(.indexUpdated) {
            try await manager.update(old.id, from: index, appVersion: "1.0.0", confirmed: approval)
        }
        XCTAssertTrue(try Data(contentsOf: paths.pluginLibraryFile) == bytes)
    }

    private enum Outcome: CaseIterable {
        case success, download, corrupt, incompatible, cancel, stop, quit, write, rollback, uncertain, disconnect
    }

    @MainActor
    func testUpgradeEntryLocalReplacementPreservesOriginalConnection() async throws {
        for outcome in Outcome.allCases {
            do { try await exerciseReplacement(outcome) }
            catch { XCTFail("Replacement scenario \(outcome) threw \(error)") }
        }
    }

    @MainActor
    private func exerciseReplacement(_ outcome: Outcome) async throws {
        let paths = try paths()
        var artifacts = store(paths, downloadRetryDelays: [])
        let (old, index) = try await officialUpdateFixture(paths, artifacts: artifacts, originalSupportsHost: true,
                                                           replacementSupportsHost: outcome != .incompatible, local: true)
        let target = try XCTUnwrap(index.plugins.first)
        let approval = try XCTUnwrap(LocalReplacement(old, target, appVersion: "1.0.0"))
        let home = paths.root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let host = PluginHostActivation(paths: paths, home: home)
        let model = try updateModel(in: paths, hostActivation: host)
        defer { model.shutdownControl() }
        let writer = artifacts
        if [.write, .rollback, .uncertain].contains(outcome) {
            artifacts.writeLibraryForTesting = { library, directory in
                if outcome == .write || (outcome == .uncertain && library.plugins == [old]) {
                    throw PluginStoreError.storeUnavailable
                }
                try writer.writeLibrary(library, in: directory)
                if library.plugins != [old] { throw PluginStoreError.storeUnavailable }
            }
        }
        let manager = PluginManager(model: model, artifacts: artifacts, autoRefreshIndex: false)
        let rt = try XCTUnwrap(model.runtimes.first)
        _ = try await PluginTestService.seedActivation(manager, model: model, id: old.id,
                                                       selection: .init(accountFlag: rt.id.rawValue))
        let secrets = PluginSecrets(paths: paths)
        let credential = try XCTUnwrap(secrets.load(rt.id, plugin: old.id))
        let files = [home.appendingPathComponent(".claude/settings.json"), paths.pluginHostActivationFile,
                     paths.accountPluginsFile(rt.id)]
        let before = try files.map { try Data(contentsOf: $0) }
        let library = try Data(contentsOf: paths.pluginLibraryFile)
        if outcome == .download { FixtureProtocol.handle = { _ in .init(status: 404, body: Data()) } }
        if outcome == .corrupt { FixtureProtocol.handle = { _ in .init(body: Data(repeating: 0, count: target.size)) } }
        if outcome == .stop {
            let other = try XCTUnwrap(model.runtimes.last)
            _ = try await manager.enable(old.id, selection: .init(accountFlag: other.id.rawValue))
            other.setVMStateForTesting(.running)
        }
        let job = Task { @MainActor in
            try await manager.update(old.id, from: index, appVersion: "1.0.0", confirmed: approval,
                                     stopTimeout: .milliseconds(50)) {
                if outcome == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
                if outcome == .quit { model.stopAll {} }
                if outcome == .disconnect { _ = try? manager.unuse() }
                if outcome == .incompatible { XCTFail("Should reject before stopping") }
            }
        }
        let success = outcome == .success || outcome == .disconnect
        do {
            let item = try await job.value
            XCTAssertTrue(success, "\(outcome)")
            XCTAssertEqual(item.source, .official)
            XCTAssertEqual(item.sha256, target.sha256)
        } catch {
            XCTAssertFalse(success, "\(outcome)")
            switch outcome {
            case .incompatible: XCTAssertEqual(error as? PluginManager.UpdateFailure, .activeHostInterfaceUnavailable)
            case .download: XCTAssertEqual(error as? PluginStoreError, .invalidDownload)
            case .corrupt: XCTAssertEqual(error as? PluginStoreError, .pluginInvalid)
            case .uncertain: XCTAssertNil(manager.library)
            case .quit: XCTAssertTrue(model.isQuitting)
            case .cancel:
                XCTAssertTrue(job.isCancelled)
                XCTAssertTrue(error is CancellationError)
            default: XCTAssertEqual(error as? PluginManager.UpdateFailure, .retainedOldVersion)
            }
        }
        XCTAssertTrue(try artifactExists(old.sha256, in: paths))
        XCTAssertEqual(try artifactExists(target.sha256, in: paths), success || outcome == .uncertain)
        if outcome == .disconnect {
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginHostActivationFile.path))
            return
        }
        XCTAssertTrue(try files.map { try Data(contentsOf: $0) } == before)
        XCTAssertTrue(try secrets.load(rt.id, plugin: old.id) == credential)
        if outcome == .uncertain || outcome == .quit {
            var failures = [Error]()
            // Quitting closes account writes on the old store. Launch uses a fresh one.
            let reopened = AccountStore(paths: paths, secrets: model.store.secrets, hostActivation: host)
            try reopened.prepareDirectories()
            PluginManager.recoverAtLaunch(store: reopened, failures: &failures)
            XCTAssertTrue(failures.isEmpty, "\(outcome)")
            XCTAssertTrue(try files.map { try Data(contentsOf: $0) } == before)
            XCTAssertTrue(try secrets.load(rt.id, plugin: old.id) == credential)
            XCTAssertEqual(reopened.pluginLibrary?.plugins.first?.sha256, outcome == .quit ? old.sha256 : target.sha256)
            XCTAssertTrue(try artifactExists(old.sha256, in: paths))
            if outcome == .quit { return }
            let record = try XCTUnwrap(PluginRollbackStore.read(artifacts.tryLibraryLock()).entries[old.id])
            XCTAssertEqual(record.replacedSHA256, target.sha256)
            XCTAssertEqual(record.previous, old)
            _ = try manager.list()
        } else if !success {
            XCTAssertEqual(manager.library?.plugins, [old])
            if outcome != .rollback { XCTAssertTrue(try Data(contentsOf: paths.pluginLibraryFile) == library) }
        }
        let service = PluginTestService()
        defer { service.stop(rt) }
        try await service.start(rt, entry: XCTUnwrap(manager.library?.plugins.first))
        let proxy = rt.plugins.proxy
        let probe = PluginConnectionTest(credential: credential, proxy: proxy,
                                         revision: try XCTUnwrap(proxy.revision(for: credential)))
        let modelID = try PluginConnectionTest.chooseModel(await probe.request(deadline: .now + .seconds(3)))
        try PluginConnectionTest.verifyAnswer(await probe.request(model: modelID, deadline: .now + .seconds(3)))
        XCTAssertEqual(service.counts.1, 1)
    }

    @MainActor
    private func updateModel(in paths: CCHPaths, hostActivation: PluginHostActivation? = nil) throws -> AppModel {
        _ = NSApplication.shared
        let accountStore = AccountStore(paths: paths, secrets: MemorySecretStore())
        try accountStore.prepareDirectories()
        for id in [Self.pluginID, "hello-http-other"] {
            _ = try seedFixedAccount(XCTUnwrap(AccountID(id)), in: accountStore)
        }
        return try AppModel(paths: paths, secrets: accountStore.secrets, hostActivation: hostActivation)
    }

    private func officialUpdateFixture(_ paths: CCHPaths, artifacts: PluginArtifactStore,
                                       minAppVersion: String? = nil, originalSupportsHost: Bool = false,
                                       replacementSupportsHost: Bool = false, local: Bool = false) async throws -> (PluginLibrary.Entry, PluginIndex) {
        let (url, archive) = try makeArchive(in: paths, version: "0.2.0", supportsHost: originalSupportsHost)
        FixtureProtocol.handle = { _ in .init(body: archive) }
        let index = try await artifacts.acceptSignedIndex(signed(payload(archive, serial: 1, version: "0.2.0")))
        let item = local ? try await artifacts.addLocal(url)
            : try await artifacts.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        let (_, update) = try makeArchive(in: paths, manifestEntry: "bin/hello-http-next", executablePath: "bin/hello-http-next",
                                          version: "0.10.0",
                                          name: "Hello HTTP Next", description: "新版示例", supportsHost: replacementSupportsHost)
        FixtureProtocol.handle = { _ in .init(body: update) }
        let next = try await artifacts.acceptSignedIndex(signed(payload(update, serial: 2, version: "0.10.0",
                                                                         minAppVersion: minAppVersion)))
        return (item, next)
    }

    private func artifactExists(_ hash: String, in paths: CCHPaths) throws -> Bool {
        FileManager.default.fileExists(atPath: try XCTUnwrap(paths.pluginArtifact(hash)).path)
    }

    func testIndexRejectsRedirectsNonOKResponsesAndContentEncoding() async throws {
        let paths = try paths()
        let store = store(paths)
        let (_, archive) = try makeArchive(in: paths)
        let envelope = try signed(payload(archive, serial: 1))
        let redirect = try XCTUnwrap(URL(string: Self.archiveURL))
        let replies: [FixtureProtocol.Reply] = [
            .redirect(status: 301, location: Self.archiveURL, to: redirect),
            .redirect(status: 302, location: Self.archiveURL, to: redirect),
            .init(status: 204, body: envelope),
            .init(status: 206, body: envelope),
            .init(headers: ["Content-Encoding": "gzip"], body: envelope),
        ]
        let allowedIndexURLs = [PluginIndex.officialV2URL, PluginIndex.officialURL]
        for reply in replies {
            FixtureProtocol.handle = { request in
                XCTAssertTrue(request.url.map(allowedIndexURLs.contains) == true)
                return request.url.map(allowedIndexURLs.contains) == true ? reply : .init(status: 500, body: Data())
            }
            await assertFailure(.invalidDownload) { _ = try await store.fetchOfficialIndex() }
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginIndexStateFile.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginPartDir.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginLibraryFile.path))
        }
    }

    func testArchiveRejectsInvalidRedirectsAndFramingWithoutLosingResumeData() async throws {
        let paths = try paths()
        let (_, archive) = try makeArchive(in: paths)
        let store = store(paths)
        let index = try await store.acceptSignedIndex(signed(payload(archive, serial: 1)))
        let prefix = archive.prefix(archive.count / 2)
        let partial = paths.pluginPartDir.appendingPathComponent("\(Self.digest(archive)).part")
        try FileOps.writeAtomically(prefix, to: partial, mode: 0o600)
        XCTAssertEqual(chmod(paths.pluginPartDir.path, 0o700), 0)
        let invalidLocations = [
            "http://cchouse.app/plugins/hello-http.tar.gz",
            "https://hello-http@example.invalid/plugins/hello-http.tar.gz",
            "https://cchouse.app:443/plugins/hello-http.tar.gz",
            "https://CCHOUSE.APP/plugins/hello-http.tar.gz",
            "/plugins/%2e%2e/hello-http.tar.gz",
            "/plugins/%ZZ/hello-http.tar.gz",
        ]
        let initial = try XCTUnwrap(URL(string: Self.archiveURL))
        let redirects: [FixtureProtocol.Reply] = try invalidLocations.map { location in
            let target = try XCTUnwrap(URL(string: location, relativeTo: initial)?.absoluteURL)
            return .redirect(status: 302, location: location, to: target)
        }
        let replies = redirects + [
            .init(status: 404, body: archive),
            .init(headers: ["Content-Encoding": "gzip"], body: archive),
            .init(status: 206, headers: ["Content-Range": "bytes 0-0/1"], body: archive),
            .init(headers: ["Content-Range": "bytes 0-0/1"], body: archive),
            .init(headers: ["Content-Length": String(archive.count + 1)], body: archive),
        ]
        for (caseNumber, reply) in replies.enumerated() {
            FixtureProtocol.handle = { request in
                XCTAssertEqual(request.url, initial)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=\(prefix.count)-")
                return request.url == initial ? reply : .init(status: 500, body: Data())
            }
            await assertFailure(.invalidDownload) {
                _ = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
            }
            XCTAssertEqual(try Data(contentsOf: partial), prefix, "case \(caseNumber)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginLibraryFile.path))
        }
    }

    func testArchiveAllowsThreeHTTPSRedirectsAndRejectsTheFourth() async throws {
        let paths = try paths()
        let (_, archive) = try makeArchive(in: paths)
        let store = store(paths)
        let index = try await store.acceptSignedIndex(signed(payload(archive, serial: 1)))
        let start = try XCTUnwrap(URL(string: Self.archiveURL))
        let urls = [start] + (1...4).map { start.deletingPathExtension().appendingPathExtension("\($0).gz") }
        // The rejected fourth target would have produced a valid archive if contacted.
        for allowed in [false, true] {
            let landing = allowed ? 3 : 4
            FixtureProtocol.handle = { request in
                guard let offset = urls.firstIndex(where: { $0 == request.url }) else {
                    XCTFail("unexpected redirect target")
                    return .init(status: 500, body: Data())
                }
                if offset == landing {
                    XCTAssertTrue(allowed, "the fourth redirect was followed")
                    XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "cchouse")
                    XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                    return .init(body: archive)
                }
                let next = urls[offset + 1]
                return .redirect(status: 302, location: next.absoluteString, to: next)
            }
            if allowed {
                let item = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
                XCTAssertEqual(item.sha256, Self.digest(archive))
            } else {
                await assertFailure(.invalidDownload) {
                    _ = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
                }
                let partial = paths.pluginPartDir.appendingPathComponent("\(Self.digest(archive)).part")
                XCTAssertTrue(try Data(contentsOf: partial).isEmpty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginLibraryFile.path))
            }
        }
    }

    func testPublishExpiryRetainsResumableArchiveAndNeverRegisters() async throws {
        let paths = try paths()
        let (_, archive) = try makeArchive(in: paths)
        let clock = Clock()
        let store = store(paths, now: { clock.time })
        let firstEnvelope = try signed(payload(archive, serial: 1))
        let first = try await store.acceptSignedIndex(firstEnvelope)
        FixtureProtocol.handle = { _ in
            clock.expire()
            return .init(body: archive)
        }
        await assertFailure(.indexExpired) {
            _ = try await store.installOfficial(id: Self.pluginID, from: first, appVersion: "1.0.0")
        }
        let sha256 = Self.digest(archive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginLibraryFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(paths.pluginArtifact(sha256)).path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: paths.pluginSHA256Dir.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: paths.pluginPartDir.appendingPathComponent("\(sha256).part")), archive)
        let secondEnvelope = try signed(payload(archive, serial: 2, issued: "2026-12-02T00:00:00Z",
                                                expires: "2026-12-03T00:00:00Z"))
        let second = try await store.acceptSignedIndex(secondEnvelope)
        FixtureProtocol.handle = { _ in
            XCTFail("complete archive should resume at verification")
            return .init(status: 500, body: Data())
        }
        _ = try await store.installOfficial(id: Self.pluginID, from: second, appVersion: "1.0.0")
    }

    func testIndexCommitWaitsForInstallLock() async throws {
        let paths = try paths()
        let (_, archive) = try makeArchive(in: paths)
        let store = store(paths)
        let first = try await store.acceptSignedIndex(signed(payload(archive, serial: 1)))
        let next = try signed(payload(archive, serial: 2))
        let activeDownload = expectation(description: "download holds the library lock")
        let finishedCommit = expectation(description: "new index committed")
        let unblock = DispatchSemaphore(value: 0)
        FixtureProtocol.handle = { _ in
            activeDownload.fulfill()
            XCTAssertEqual(unblock.wait(timeout: .now() + 5), .success)
            return .init(body: archive)
        }
        let install = Task { try await store.installOfficial(id: Self.pluginID, from: first, appVersion: "1.0.0") }
        await fulfillment(of: [activeDownload], timeout: 3)
        let commit = Task {
            defer { finishedCommit.fulfill() }
            return try await self.store(paths).acceptSignedIndex(next)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let persisted = try PluginJSON.decode(PluginIndexState.self, from: Data(contentsOf: paths.pluginIndexStateFile), limit: 1024)
        XCTAssertEqual(persisted.serial, 1)
        unblock.signal()
        await fulfillment(of: [finishedCommit], timeout: 3)
        _ = try await install.value
        let committed = try await commit.value
        XCTAssertEqual(committed.serial, 2)
    }

    func testArchiveChecksumAndLengthMismatch() async throws {
        let paths = try paths()
        let (_, archive) = try makeArchive(in: paths)
        let store = store(paths)
        let signedIndex = try signed(payload(archive, serial: 1))
        let index = try await store.acceptSignedIndex(signedIndex)

        FixtureProtocol.handle = { _ in .init(body: archive + Data([0])) }
        await assertFailure(.invalidDownload) {
            _ = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        }
        var invalid = archive
        invalid[0] ^= 1
        let wrongBytes = invalid
        FixtureProtocol.handle = { _ in .init(body: wrongBytes) }
        await assertFailure(.pluginInvalid) {
            _ = try await store.installOfficial(id: Self.pluginID, from: index, appVersion: "1.0.0")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginLibraryFile.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: paths.pluginPartDir.path).isEmpty)
    }

    func testArchiveRejectsUnsafeEntriesAndAliasesOnAvailableVolumes() async throws {
        var volumes = [FileManager.default.temporaryDirectory]
        if let caseSensitive = ProcessInfo.processInfo.environment["CCH_CASE_SENSITIVE_ROOT"] {
            volumes.append(URL(fileURLWithPath: caseSensitive, isDirectory: true))
        }
        for volume in volumes {
            let paths = try paths(in: volume)
            let store = store(paths)
            let invalid: [[TarMember]] = [
                [.init("bin/link", type: 50)], [.init("bin/hard", type: 49)], [.init("bin/device", type: 51)],
                [.init("../hello-http")], [.init("/hello-http")], [.init("bin//hello-http")],
                [.init("bin/setuid", mode: 0o4755)], [.init("bin/sticky", mode: 0o1755)],
                [.init("bin/empty/", type: 53, mode: 0o755), .init("bin/empty", type: 53, mode: 0o755)],
                [.init("bin/hello-http")], [.init("bin/HELLO-HTTP")], [.init("BIN/readme")],
                [.init("share/Straße/readme"), .init("share/STRASSE/hello-http")],
                [.init("share/Å/readme"), .init("share/å/hello-http")],
                [.init("share/A\u{030A}/hello-http")],
                [.init("bin", data: Data([1]))], [.init("bin/hello-http/child")],
                [.init("a/b/c/d/e/f/g/h/i")], [.init(String(repeating: "a", count: 256), paxPath: true)],
                [.init("PaxHeader", type: 120, data: Self.pax("SCHILY.xattr.hello-http=unexpected")), .init("asset")],
                [.init("PaxHeader", type: 120, data: Self.pax("path=../hello-http")), .init("asset")],
                [.init("PaxHeader", type: 103, data: Self.pax("path=hello-http"))],
            ]
            for members in invalid {
                let (url, _) = try makeArchive(in: paths, extra: members)
                do {
                    _ = try await store.addLocal(url)
                    XCTFail("accepted tar paths \(members.map(\.path))")
                } catch { XCTAssertEqual(error as? PluginStoreError, .pluginInvalid, "\(members.map(\.path))") }
            }
            let (wrongEntry, _) = try makeArchive(in: paths, manifestEntry: "BIN/hello-http")
            await assertFailure(.pluginInvalid) { _ = try await store.addLocal(wrongEntry) }
            let (script, _) = try makeArchive(in: paths, executable: Data("#!/bin/sh\n".utf8))
            await assertFailure(.pluginInvalid) { _ = try await store.addLocal(script) }

            let longPath = "share/" + String(repeating: "a", count: 110) + "/hello-http"
            let (valid, _) = try makeArchive(in: paths, extra: [.init(longPath, paxPath: true)])
            let item = try await store.addLocal(valid)
            let published = try XCTUnwrap(paths.pluginArtifact(item.sha256))
            try assertPublishedTree(published)
            XCTAssertTrue(FileManager.default.fileExists(atPath: published.appendingPathComponent(longPath).path))
        }
    }

    func testExistingArtifactIsReverifiedAndCorruptionPreserved() async throws {
        let paths = try paths()
        let (url, _) = try makeArchive(in: paths)
        let store = store(paths)
        let first = try await store.addLocal(url)
        let root = try XCTUnwrap(paths.pluginArtifact(first.sha256))
        let before = try FileManager.default.attributesOfItem(atPath: root.path)[.systemFileNumber] as? UInt64
        for mode: mode_t in [0o555, 0o700] {
            // Simulate interruption before registration, with and without the final seal.
            try FileManager.default.removeItem(at: paths.pluginLibraryFile)
            XCTAssertEqual(chmod(root.path, mode), 0)
            let reused = try await store.addLocal(url)
            XCTAssertEqual(reused.treeSHA256, first.treeSHA256)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: root.path)[.systemFileNumber] as? UInt64, before)
            try assertPublishedTree(root)
        }

        try FileManager.default.removeItem(at: paths.pluginLibraryFile)
        XCTAssertEqual(chmod(root.path, 0o700), 0)
        let resource = root.appendingPathComponent("share/doc/readme.txt")
        XCTAssertEqual(chmod(resource.path, 0o644), 0)
        let tampered = Data("no\n".utf8)
        try tampered.write(to: resource)
        XCTAssertEqual(chmod(resource.path, 0o444), 0)
        await assertFailure(.pluginInvalid) { _ = try await store.addLocal(url) }
        XCTAssertEqual(try Data(contentsOf: resource), tampered)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginLibraryFile.path))
    }

    private func attributeNames(_ fd: Int32) -> [String]? {
        var names = [CChar](repeating: 0, count: 4096)
        let count = flistxattr(fd, &names, names.count, XATTR_SHOWCOMPRESSION)
        guard count >= 0 else { return nil }
        return names.prefix(count).split(separator: 0).map { String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }
    }

    private func assertMetadataRejected(_ fd: Int32, line: UInt = #line) {
        XCTAssertThrowsError(try PluginFiles.requirePlainMetadata(fd), line: line) {
            XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid, line: line)
        }
    }

    // Issue #672: Swift 6.2.1 passed the address of the array variable, not its bytes, to `flistxattr`.
    // macOS may add provenance to files a test creates, so the first two samples are system directories;
    // their attributes belong to the host, and a host that differs only skips that sample.
    func testPlainMetadataAcceptsNoAttributes() throws {
        let directory = PluginDirectory(fd: open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        guard attributeNames(directory.fd) == [] else { throw XCTSkip("/ has extended attributes on this host") }
        XCTAssertNoThrow(try PluginFiles.requirePlainMetadata(directory.fd))
    }

    func testPlainMetadataRejectsForeignAttributeThatFitsTheBuffer() throws {
        let directory = PluginDirectory(fd: open("/usr", O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        guard attributeNames(directory.fd) == ["com.apple.rootless"] else {
            throw XCTSkip("/usr does not carry only com.apple.rootless on this host")
        }
        assertMetadataRejected(directory.fd)
    }

    func testPlainMetadataAllowsOnlyTheProvenanceAttribute() throws {
        let provenance = "com.apple.provenance"
        let root = try XCTUnwrap(PluginDirectory.openRoot(try paths().root, prepare: false))
        let file = try root.createFile("created")
        if attributeNames(file.fileDescriptor) == [] {
            guard fsetxattr(file.fileDescriptor, provenance, "", 0, 0, 0) == 0 else {
                throw XCTSkip("this host refuses to set \(provenance): errno \(errno)")
            }
        }
        guard attributeNames(file.fileDescriptor) == [provenance] else {
            throw XCTSkip("no file with only \(provenance) on this host")
        }
        XCTAssertNoThrow(try PluginFiles.requirePlainMetadata(file.fileDescriptor))
    }

    func testPlainMetadataRejectsOtherAndOverlongAttributeNames() throws {
        let root = try XCTUnwrap(PluginDirectory.openRoot(try paths().root, prepare: false))
        for name in ["x", String(repeating: "x", count: 100)] {
            let file = try root.createFile("file-\(name.count)")
            XCTAssertEqual(fsetxattr(file.fileDescriptor, name, "", 0, 0, 0), 0)
            XCTAssertEqual(attributeNames(file.fileDescriptor)?.contains(name), true)
            assertMetadataRejected(file.fileDescriptor)
        }
    }

    /// Issue #672: `readlinkat` on the system alias had the same array conversion.
    func testOpenRootFollowsTheSystemTemporaryAlias() throws {
        let alias = try XCTUnwrap(PluginDirectory.openRoot(URL(fileURLWithPath: "/tmp", isDirectory: true), prepare: false))
        let real = try XCTUnwrap(PluginDirectory.openRoot(URL(fileURLWithPath: "/private/tmp", isDirectory: true), prepare: false))
        XCTAssertTrue(alias.matches(real))
    }

    func testSettingsAcceptTrustedRootAliasButRejectAccountPathAliases() throws {
        let original = try paths()
        let aliases = try paths()
        let id = try XCTUnwrap(AccountID(Self.pluginID))
        let alias = aliases.root.appendingPathComponent("hello-http")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original.root.deletingLastPathComponent())
        let paths = CCHPaths(root: alias.appendingPathComponent(original.root.lastPathComponent))
        XCTAssertEqual(AccountPluginSettings.read(id, in: paths), .missing)

        try FileManager.default.createDirectory(at: original.accountDir(id), withIntermediateDirectories: true)
        let uuid = UUID()
        let json = #"{"version":1,"account_instance_uuid":"\#(uuid)","plugins":{"hello-http":{"enabled":true}}}"#
        let data = Data(json.utf8)
        try FileOps.writeAtomically(data, to: original.accountPluginsFile(id), mode: 0o600)
        guard case .available(let settings) = AccountPluginSettings.read(id, in: paths) else {
            return XCTFail("trusted root alias should resolve")
        }
        XCTAssertEqual(settings.accountInstanceUUID, uuid)
        XCTAssertEqual(settings.plugins[Self.pluginID]?.enabled, true)

        let account = original.accountDir(id)
        let moved = original.root.appendingPathComponent("old-hello-http")
        try FileManager.default.moveItem(at: account, to: moved)
        try FileManager.default.createSymbolicLink(at: account, withDestinationURL: moved)
        XCTAssertEqual(AccountPluginSettings.read(id, in: paths), .unreadable)
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("plugins.json")), data)
    }

    func testVMPluginShareEligibilityAndIdentity() throws {
        let paths = try paths()
        let id = try XCTUnwrap(AccountID(Self.pluginID))
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        try Data(count: 4096).write(to: paths.disk(id))
        _ = try VZEFIVariableStore(creatingVariableStoreAt: paths.efi(id))
        var sockets: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_DGRAM, 0, &sockets), 0)
        defer { sockets.forEach { close($0) } }

        func build(configured mode: NetworkMode, boot: NetworkMode, pending: Bool = false) throws -> VMFactory.Built {
            let proxy = pending ? AccountConfig.Proxy.pendingBinding(for: id)
                : .init(mode: "single", proto: "socks5", endpointLabel: "hello-http", keychainRef: AccountConfig.keychainRef(for: id))
            let configuration = AccountConfig(id: id, displayName: "Hello HTTP", macAddress: "02:11:22:33:44:55",
                                              cpus: 2, memoryMiB: 3072, network: mode, proxy: proxy,
                                              machineIdB64: VZGenericMachineIdentifier().dataRepresentation.base64EncodedString())
            return try VMFactory.buildConfiguration(.init(config: configuration, paths: paths, network: boot,
                                                           gatewayFD: boot == .hostDirect ? nil : sockets[1],
                                                           displayPixels: CGSize(width: 1280, height: 800),
                                                           consoleLog: paths.root.appendingPathComponent("console.log")))
        }

        let built = try build(configured: .fixedNode, boot: .fixedNode)
        XCTAssertTrue(built.pluginDeviceAttached)
        XCTAssertNil(built.pluginDeviceUnavailableReason)
        let pin = try XCTUnwrap(built.pluginShareRoot)
        let devices = built.config.directorySharingDevices.compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
        let plugin = try XCTUnwrap(devices.first { $0.tag == VMFactory.pluginTag })
        let share = try XCTUnwrap(plugin.share as? VZSingleDirectoryShare)
        XCTAssertTrue(share.directory.isReadOnly)
        XCTAssertEqual(share.directory.url, pin.url)
        XCTAssertTrue(pin.isStillInPlace(in: paths))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: paths.pluginSHA256Dir.path).isEmpty)
        let offline = try build(configured: .fixedNode, boot: .offline)
        XCTAssertFalse(offline.pluginDeviceAttached)
        XCTAssertNil(offline.pluginDeviceUnavailableReason)
        XCTAssertFalse(try build(configured: .hostDirect, boot: .hostDirect).pluginDeviceAttached)
        XCTAssertFalse(try build(configured: .offline, boot: .fixedNode).pluginDeviceAttached)
        XCTAssertFalse(try build(configured: .fixedNode, boot: .fixedNode, pending: true).pluginDeviceAttached)

        let moved = paths.root.appendingPathComponent("old-hello-http", isDirectory: true)
        try FileManager.default.moveItem(at: paths.pluginSHA256Dir, to: moved)
        try FileManager.default.createSymbolicLink(at: paths.pluginSHA256Dir, withDestinationURL: moved)
        XCTAssertFalse(pin.isStillInPlace(in: paths))
        let unavailable = try build(configured: .fixedNode, boot: .fixedNode)
        XCTAssertFalse(unavailable.pluginDeviceAttached)
        XCTAssertEqual(unavailable.pluginDeviceUnavailableReason, .storeUnavailable)
    }

    private func assertPublishedTree(_ root: URL) throws {
        for (path, mode) in [("", 0o555), ("bin", 0o555), ("bin/hello-http", 0o555),
                             ("plugin.json", 0o444), ("share/empty", 0o555), ("share/doc/readme.txt", 0o444)] {
            let url = path.isEmpty ? root : root.appendingPathComponent(path)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, mode, path)
        }
    }

    private func payload(_ archive: Data, serial: UInt64, url: String = archiveURL,
                         issued: String = issued, expires: String = expires, version: String = "0.1.0",
                         minAppVersion: String? = nil, id: String = pluginID) throws -> Data {
        var entry: [String: Any] = [
            "id": id, "name": "Hello HTTP", "version": version, "sha256": Self.digest(archive),
            "size": archive.count, "url": url
        ]
        if let minAppVersion { entry["min_app_version"] = minAppVersion }
        return try JSONSerialization.data(withJSONObject: [
            "format": "cchouse-plugin-index", "version": 1, "serial": serial,
            "issued_at": issued, "expires_at": expires, "plugins": [entry]
        ], options: [.sortedKeys])
    }

    private func signed(_ data: Data, using original: Data? = nil, keyID: String? = nil,
                        signature: (String) -> String = { $0 }) throws -> Data {
        let rawSignature = try signingKey.signature(for: Data("cchouse-plugin-index-v1\0".utf8) + (original ?? data))
        return try JSONSerialization.data(withJSONObject: [
            "payload": Self.base64URL(data),
            "signatures": [["key_id": keyID ?? String(Self.digest(signingKey.publicKey.rawRepresentation).prefix(16)),
                            "sig": signature(Self.base64URL(rawSignature))]]
        ])
    }

    private static func digest(_ data: Data) -> String { PluginTreeDigest.hex(SHA256.hash(data: data)) }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func noncanonicalBase64(_ value: String) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let last = alphabet.firstIndex(of: value.last!)!
        return String(value.dropLast()) + String(alphabet[last + 1])
    }

    private static let elf: Data = {
        var data = Data(repeating: 0, count: 64)
        data.replaceSubrange(0..<7, with: [0x7f, 69, 76, 70, 2, 1, 1])
        data[16] = 2
        data[18] = 183
        data[20] = 1
        data[52] = 64
        return data
    }()

    private func makeArchive(in paths: CCHPaths, extra: [TarMember] = [], manifestEntry: String = "bin/hello-http",
                             executable: Data = elf, executablePath: String = "bin/hello-http",
                             version: String = "0.1.0", name: String = "Hello HTTP", description: String? = nil,
                             supportsHost: Bool = false, id: String = pluginID) throws -> (URL, Data) {
        let detail = description.map { #","description":"\#($0)""# } ?? ""
        let policy = supportsHost
            ? #"{"methods":["GET","POST"],"path_prefixes":["/v1/"],"response_types":["application/json","text/event-stream"],"extra_request_headers":["anthropic-version"]}"#
            : #"{"methods":["GET"],"path_prefixes":["/"],"response_types":["text/plain"]}"#
        let capabilities = supportsHost ? #"["http","sse"]"# : #"["http"]"#
        let manifest = #"{"schema":0,"id":"\#(id)","name":"\#(name)","version":"\#(version)","arch":"linux-arm64","entry":"\#(manifestEntry)","health":{"path":"/healthz"},"http":\#(policy),"capabilities":\#(capabilities)\#(detail)}"#
        var tar = Data()
        let entries: [TarMember] = [
            .init("plugin.json", data: Data(manifest.utf8)),
            .init(executablePath, mode: 0o755, data: executable),
            .init("share/empty/", type: 53, mode: 0o755),
            .init("share/doc/readme.txt", data: Data("hi\n".utf8))
        ]
        for entry in entries + extra {
            if entry.paxPath {
                tar.append(TarMember("PaxHeader", type: 120, data: Self.pax("path=\(entry.path)")).record())
                tar.append(TarMember("asset", type: entry.type, mode: entry.mode, data: entry.data).record())
            } else {
                tar.append(entry.record())
            }
        }
        tar.append(Data(repeating: 0, count: 1024))
        let url = paths.root.appendingPathComponent("hello-http.tar.gz")
        let gz = try XCTUnwrap(gzopen(url.path, "wb"))
        let written = tar.withUnsafeBytes { gzwrite(gz, $0.baseAddress, UInt32($0.count)) }
        XCTAssertEqual(Int(written), tar.count)
        XCTAssertEqual(gzclose(gz), Z_OK)
        return (url, try Data(contentsOf: url))
    }

    private static func pax(_ body: String) -> Data {
        var length = body.utf8.count + 3
        while length != body.utf8.count + String(length).count + 2 {
            length = body.utf8.count + String(length).count + 2
        }
        return Data("\(length) \(body)\n".utf8)
    }

    private struct TarMember {
        let path: String
        let type: UInt8
        let mode: Int
        let data: Data
        let paxPath: Bool

        init(_ path: String, type: UInt8 = 48, mode: Int = 0o644, data: Data = Data(), paxPath: Bool = false) {
            self.path = path
            self.type = type
            self.mode = mode
            self.data = data
            self.paxPath = paxPath
        }

        func record() -> Data {
            var block = Data(repeating: 0, count: 512)
            func write(_ value: String, at offset: Int) {
                block.replaceSubrange(offset..<(offset + value.utf8.count), with: value.utf8)
            }
            write(path, at: 0)
            write(String(format: "%07o", mode), at: 100)
            write(String(format: "%011o", data.count), at: 124)
            write("        ", at: 148)
            block[156] = type
            write("ustar\0" + "00", at: 257)
            let sum = block.reduce(0) { $0 + Int($1) }
            write(String(format: "%06o", sum) + "\0 ", at: 148)
            return block + data + Data(repeating: 0, count: (512 - data.count % 512) % 512)
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = fixedNow
        var time: Date { lock.withLock { value } }

        func expire() { lock.withLock { value.addTimeInterval(24 * 3600) } }
    }

    private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
        struct Reply {
            var status = 200
            var headers: [String: String] = [:]
            let body: Data
            var redirect: URL?
            var error: Error? = nil
            var waitBeforeError: (@Sendable () -> Void)? = nil

            static func redirect(status: Int, location: String, to url: URL) -> Self {
                .init(status: status, headers: ["Location": location], body: Data(), redirect: url)
            }
        }

        private static let lock = NSLock()
        private static var handler: ((URLRequest) -> Reply)?
        static var handle: ((URLRequest) -> Reply)? {
            get { lock.withLock { handler } }
            set { lock.withLock { handler = newValue } }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let reply = Self.handle?(request), let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: reply.status,
                                                 httpVersion: "HTTP/1.1", headerFields: reply.headers)
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            if let redirect = reply.redirect {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirect), redirectResponse: response)
                return
            }
            if let error = reply.error, reply.body.isEmpty {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            if let error = reply.error {
                let client = self.client
                let wait = reply.waitBeforeError
                DispatchQueue.global().async {
                    wait?()
                    client?.urlProtocol(self, didFailWithError: error)
                }
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    private func assertFailure(_ expected: PluginStoreError, file: StaticString = #filePath, line: UInt = #line,
                               _ work: () throws -> Void) {
        XCTAssertThrowsError(try work(), file: file, line: line) {
            XCTAssertEqual($0 as? PluginStoreError, expected, file: file, line: line)
        }
    }

    private func assertFailure(_ expected: PluginStoreError, file: StaticString = #filePath, line: UInt = #line,
                               _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? PluginStoreError, expected, file: file, line: line)
        }
    }
}

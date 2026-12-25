import AppKit
import CCHCore
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class StoreControlDiskHygieneTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-hygiene-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func installBase(in paths: CCHPaths, version: String = "13.20261204.1") throws {
        try FileManager.default.createDirectory(at: paths.baseDir, withIntermediateDirectories: true)
        let diskBytes = Data("source".utf8), efiBytes = Data("efi".utf8)
        try diskBytes.write(to: paths.baseDisk)
        try efiBytes.write(to: paths.baseEFI)
        func sha256Hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        try BaseManifest(version: version, diskID: sha256Hex(Data(version.utf8)),
                         diskSHA256: sha256Hex(diskBytes), diskSize: UInt64(diskBytes.count),
                         efiSHA256: sha256Hex(efiBytes)).encoded().write(to: paths.baseManifest)
    }

    private func makeStoreWithBase() throws -> (CCHPaths, AccountStore) {
        let paths = CCHPaths(root: root)
        try DataLayout.prepare(root)
        try installBase(in: paths)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        return (paths, store)
    }

    // MARK: - M-39: Display name trim, length limit, and disk-wide uniqueness on create & restore

    func testAccountStoreCreateEnforcesTrimLengthAndUniqueness() throws {
        let (_, store) = try makeStoreWithBase()

        let first = try store.create(
            id: AccountID("acc-one")!,
            displayName: "  Work Account  ",
            network: .offline, node: nil, secret: nil, probe: nil
        )
        XCTAssertEqual(first.displayName, "Work Account", "create() must normalize leading/trailing whitespace")

        // Empty / whitespace-only rejected
        XCTAssertThrowsError(try store.create(
            id: AccountID("acc-empty")!,
            displayName: "   \n\t ",
            network: .offline, node: nil, secret: nil, probe: nil
        )) { error in
            guard case AccountStore.StoreError.emptyDisplayName = error else {
                return XCTFail("expected emptyDisplayName, got \(error)")
            }
        }

        // > 40 chars rejected
        let tooLong = String(repeating: "a", count: AccountStore.maxDisplayNameLength + 1)
        XCTAssertThrowsError(try store.create(
            id: AccountID("acc-long")!,
            displayName: tooLong,
            network: .offline, node: nil, secret: nil, probe: nil
        )) { error in
            guard case AccountStore.StoreError.displayNameTooLong(AccountStore.maxDisplayNameLength) = error else {
                return XCTFail("expected displayNameTooLong, got \(error)")
            }
        }

        // Case-insensitive duplicate rejected
        XCTAssertThrowsError(try store.create(
            id: AccountID("acc-dup")!,
            displayName: " work account ",
            network: .offline, node: nil, secret: nil, probe: nil
        )) { error in
            guard case AccountStore.StoreError.duplicateDisplayName(let dup) = error, dup == "work account" else {
                return XCTFail("expected duplicateDisplayName, got \(error)")
            }
        }
    }

    // MARK: - M-41: state.json .corrupt preservation + writeState lock & requireWritesOpen

    func testLoadStatePreservesCorruptBackupAndWriteStateRefusesWhenWritesClosed() throws {
        let (paths, store) = try makeStoreWithBase()
        let corruptPayload = Data("{not-valid-json!!!".utf8)
        try corruptPayload.write(to: paths.stateFile)

        let loaded = store.loadState()
        XCTAssertEqual(loaded, GlobalState(), "corrupt state.json must fall back to default GlobalState")

        let corruptBackup = paths.root.appendingPathComponent("state.json.corrupt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptBackup.path),
                      "corrupt state.json must be preserved as state.json.corrupt")
        XCTAssertEqual(try? Data(contentsOf: corruptBackup), corruptPayload)

        store.closeAccountWrites()
        XCTAssertThrowsError(try store.writeState(GlobalState())) { error in
            guard case AccountStore.StoreError.quitting = error else {
                return XCTFail("expected quitting, got \(error)")
            }
        }

        // Negative branch: unverified/unmarked layout must NEVER rename or mutate state.json.
        let unmarkedRoot = root.appendingPathComponent("unmarked-root", isDirectory: true)
        try FileManager.default.createDirectory(at: unmarkedRoot, withIntermediateDirectories: true)
        let unmarkedPaths = CCHPaths(root: unmarkedRoot)
        try corruptPayload.write(to: unmarkedPaths.stateFile)
        let unmarkedStore = AccountStore(paths: unmarkedPaths, secrets: MemorySecretStore())
        XCTAssertEqual(unmarkedStore.loadState(), GlobalState())
        XCTAssertTrue(FileManager.default.fileExists(atPath: unmarkedPaths.stateFile.path),
                      "loadState must not rename state.json in an unverified data root")
        XCTAssertFalse(FileManager.default.fileExists(atPath: unmarkedRoot.appendingPathComponent("state.json.corrupt").path))
        XCTAssertNil(unmarkedStore.lastStateCorruptionBackup)
    }

    // MARK: - M-41: setFolders duplicate id / shareName guard & removeFolder undo deleted-runtime guard

    func testInlineReauthorizationRefreshesIdentityAndRequestsRemount() async throws {
        let (paths, store) = try makeStoreWithBase()
        let cfg = try store.create(id: AccountID("recreated")!, displayName: "Recreated",
                                   network: .offline, node: nil, secret: nil, probe: nil)
        let rt = AccountRuntime(config: cfg, store: store)
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let project = base.appendingPathComponent("project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let original = FolderPolicy.makeFolder(try FolderPolicy.inspect(project.path), existing: [],
                                               readOnly: true, alias: "custom", root: cfg.shareRoot)
        try rt.setFolders([original])
        try fm.moveItem(at: project, to: base.appendingPathComponent("old"))
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        rt.vmState = .running
        defer { rt.vmState = .stopped }
        let revision = rt.shareFence.revision
        let before = try Data(contentsOf: paths.configFile(cfg.id))
        await rt.refreshFolderIdentities()
        guard case .needsReauthorization = rt.folderUnavailable(original) else {
            return XCTFail("Returning to overview must reveal the replaced folder")
        }
        XCTAssertNil(rt.folderIssues[original.id])
        XCTAssertEqual(rt.shareFence.revision, revision)
        XCTAssertEqual(try Data(contentsOf: paths.configFile(cfg.id)), before)
        let snap = try FolderPolicy.inspectInPlace(rawPath: original.hostPath)
        let decision = FolderPolicy.planReauthorization(existing: original, picked: snap, in: rt.config.sharedFolders,
                                                      shareRoot: cfg.shareRoot, samePath: false, dataRoot: paths.root.path)
        guard case .replace(let replacement, let updated) = decision else { return XCTFail("Expected replacement") }
        XCTAssertEqual(updated.id, original.id)
        XCTAssertTrue(updated.readOnly)
        XCTAssertEqual(updated.guestMount, original.guestMount)
        XCTAssertNotEqual(updated.identity, original.identity)
        XCTAssertEqual(updated.identity, snap.identity)
        try rt.setFolders(replacement, reauthorizing: original.id)
        XCTAssertEqual(try store.load(cfg.id).sharedFolders, [updated])
        XCTAssertNil(rt.folderIssues[original.id])
        XCTAssertNil(rt.folderUnavailable(updated))
        XCTAssertEqual(rt.shareFence.revision, revision + 1)

        // Retry of the very same identity must still verify at save time.
        rt.folderIssues[updated.id] = "retry"
        try fm.removeItem(at: project)
        XCTAssertThrowsError(try rt.setFolders(replacement, reauthorizing: updated.id))
        XCTAssertNotNil(rt.folderIssues[updated.id])
        XCTAssertEqual(rt.shareFence.revision, revision + 1)
    }

    func testOverviewDropsStaleChecksAndLeavesMountRejectionsAlone() async throws {
        let (_, store) = try makeStoreWithBase()
        let cfg = try store.create(id: AccountID("observed")!, displayName: "Observed",
                                   network: .offline, node: nil, secret: nil, probe: nil)
        let rt = AccountRuntime(config: cfg, store: store)
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let project = base.appendingPathComponent("project")
        let old = base.appendingPathComponent("old")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let folder = FolderPolicy.makeFolder(try FolderPolicy.inspect(project.path), existing: [])
        try rt.setFolders([folder])
        await rt.refreshFolderIdentities()
        XCTAssertNil(rt.folderUnavailable(folder))
        try fm.moveItem(at: project, to: old)
        await rt.refreshFolderIdentities()
        XCTAssertEqual(rt.folderUnavailable(folder), .missing)
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        await rt.refreshFolderIdentities { false }
        XCTAssertTrue(rt.changedFolderIDs.isEmpty)
        await rt.refreshFolderIdentities {
            rt.config.sharedFolders = []
            return true
        }
        XCTAssertTrue(rt.changedFolderIDs.isEmpty)
        rt.config.sharedFolders = [folder]
        await rt.refreshFolderIdentities()
        XCTAssertEqual(rt.changedFolderIDs, [folder.id])
        try fm.removeItem(at: project)
        try fm.moveItem(at: old, to: project)
        rt.folderIssues[folder.id] = "mount rejected"
        await rt.refreshFolderIdentities()
        XCTAssertTrue(rt.changedFolderIDs.isEmpty)
        XCTAssertEqual(rt.folderUnavailable(folder), .needsReauthorization("mount rejected"))
        XCTAssertEqual(rt.vmState, .stopped)
    }

    func testSetFoldersRechecksReplacementsBeforeSaving() throws {
        let (_, store) = try makeStoreWithBase()
        let cfg = try store.create(id: AccountID("reauth")!, displayName: "Reauth",
                                   network: .offline, node: nil, secret: nil, probe: nil)
        let rt = AccountRuntime(config: cfg, store: store)
        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let original = try rt.addFolder(FolderPolicy.inspect(project.path))
        try FileManager.default.removeItem(at: project)
        rt.folderIssues[original.id] = "missing"

        // Unchanged missing entries must not block unrelated edits. Any change requires a live pin.
        try rt.setFolders([original])
        let edits: [(inout AccountConfig.SharedFolder) -> Void] = [
            { $0.hostPath += "/other" }, { $0.hostDev = nil }, { $0.hostIno = nil },
            { $0.sensitiveAck.toggle() }, { $0.readOnly.toggle() }, { $0.id += "-new" }
        ]
        for edit in edits {
            var changed = original
            edit(&changed)
            XCTAssertThrowsError(try rt.setFolders([changed])) { XCTAssertTrue($0 is FolderCheckError) }
        }
        XCTAssertEqual(rt.config.sharedFolders, [original])
        XCTAssertEqual(try store.load(cfg.id).sharedFolders, [original])
        XCTAssertNotNil(rt.folderIssues[original.id])
    }

    func testSetFoldersRejectsDuplicateIDAndShareName() throws {
        let (_, store) = try makeStoreWithBase()
        let cfg = try store.create(id: AccountID("folders-1")!, displayName: "Folders",
                                   network: .offline, node: nil, secret: nil, probe: nil)
        let rt = AccountRuntime(config: cfg, store: store)

        let extRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-ext-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: extRoot) }
        let dirA = extRoot.appendingPathComponent("proj-a", isDirectory: true)
        let dirB = extRoot.appendingPathComponent("proj-b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let snapA = try FolderPolicy.inspect(dirA.path)
        let snapB = try FolderPolicy.inspect(dirB.path)
        let f1 = AccountConfig.SharedFolder(id: "same-id", hostPath: snapA.realPath, guestMount: FolderPolicy.guestShareRoot + "/proj-a", readOnly: false, identity: snapA.identity)
        let f2DupID = AccountConfig.SharedFolder(id: "same-id", hostPath: snapB.realPath, guestMount: FolderPolicy.guestShareRoot + "/proj-b", readOnly: false, identity: snapB.identity)
        XCTAssertThrowsError(try rt.setFolders([f1, f2DupID]), "setFolders must reject duplicate folder IDs")

        let f3DupName = AccountConfig.SharedFolder(id: "other-id", hostPath: snapB.realPath, guestMount: FolderPolicy.guestShareRoot + "/PROJ-A", readOnly: false, identity: snapB.identity)
        XCTAssertThrowsError(try rt.setFolders([f1, f3DupName]), "setFolders must reject duplicate shareNames")

        // FolderPolicy.shareName & validateAlias deduplicate case-insensitively (/a/Web + /b/web -> web-2).
        XCTAssertEqual(FolderPolicy.shareName(for: "/b/web", existing: ["Web"]), "web-2")
        XCTAssertNotNil(FolderPolicy.validateAlias("web", existing: ["Web"]))

        // Legacy configs with pre-existing case-duplicate pairs must still allow unrelated removals,
        // while rejecting newly introduced collisions.
        let dirC = extRoot.appendingPathComponent("proj-c", isDirectory: true)
        try FileManager.default.createDirectory(at: dirC, withIntermediateDirectories: true)
        let snapC = try FolderPolicy.inspect(dirC.path)
        let legacyUpper = AccountConfig.SharedFolder(id: "leg-1", hostPath: snapA.realPath, guestMount: FolderPolicy.guestShareRoot + "/Web", readOnly: false, identity: snapA.identity)
        let legacyLower = AccountConfig.SharedFolder(id: "leg-2", hostPath: snapB.realPath, guestMount: FolderPolicy.guestShareRoot + "/web", readOnly: false, identity: snapB.identity)
        let unrelated = AccountConfig.SharedFolder(id: "leg-3", hostPath: snapC.realPath, guestMount: FolderPolicy.guestShareRoot + "/other", readOnly: false, identity: snapC.identity)
        var legacyCfg = try store.load(cfg.id)
        legacyCfg.sharedFolders = [legacyUpper, legacyLower, unrelated]
        try store.save(legacyCfg)
        let legacyRT = AccountRuntime(config: try store.load(cfg.id), store: store)
        XCTAssertNoThrow(try legacyRT.setFolders([legacyUpper, legacyLower]),
                         "removing an unrelated folder from a legacy case-duplicate config must succeed")
        let newClash = AccountConfig.SharedFolder(id: "new-4", hostPath: snapC.realPath, guestMount: FolderPolicy.guestShareRoot + "/WEB", readOnly: false, identity: snapC.identity)
        XCTAssertThrowsError(try legacyRT.setFolders([legacyUpper, legacyLower, newClash]),
                             "introducing a new colliding shareName must still be rejected")
    }

    // MARK: - M-37: delete clears browser notice and releases runtime

    func testDeleteClearsBrowserNotice() throws {
        let (paths, store) = try makeStoreWithBase()
        _ = try store.create(id: AccountID("oauth-del")!, displayName: "OAuthDel",
                             network: .offline, node: nil, secret: nil, probe: nil)
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }

        let rt = try XCTUnwrap(model.runtime(AccountID("oauth-del")!))
        rt.browserOpened = true

        model.delete(rt)
        XCTAssertNil(model.runtime(rt.id), "deleted runtime must be removed from AppModel")
        XCTAssertFalse(rt.browserOpened, "delete() must clear browser notice for the deleted account")
    }

    // MARK: - M-40: ControlServer no process-global umask + SO_RCVTIMEO + DiagnosticsExporter atomic replace

    func testControlServerRemovesProcessGlobalUmaskAndBackupLinkClientRemovesAsyncBytes() throws {
        let sourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit")
            .standardizedFileURL

        let controlSource = try String(contentsOf: sourcesDir.appendingPathComponent("ControlServer.swift"), encoding: .utf8)
        XCTAssertFalse(controlSource.contains("umask("), "ControlServer must not mutate process-global umask")

        let backupLinkSource = try String(contentsOf: sourcesDir.appendingPathComponent("BackupLinkClient.swift"), encoding: .utf8)
        XCTAssertFalse(backupLinkSource.contains("session.bytes(for:"),
                       "BackupLinkClient must use chunked URLSessionDataDelegate instead of byte-by-byte AsyncBytes")
    }

    // MARK: - M-42: Startup cleanup removes orphan claude-bin/.install-* and run/*-xray.log

    func testStartupRecoveryCleansOrphanInstallsAndRunXrayLogs() throws {
        let (paths, _) = try makeStoreWithBase()
        let fm = FileManager.default

        let orphanInstall = paths.claudeCacheDir.appendingPathComponent(".install-stale-abc", isDirectory: true)
        let validLock = paths.claudeCacheDir.appendingPathComponent(".install.lock")
        let validVersion = paths.claudeVersionsDir.appendingPathComponent("1.0.0", isDirectory: true)
        try fm.createDirectory(at: orphanInstall, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: orphanInstall.appendingPathComponent("tmp"))
        try Data().write(to: validLock)
        try fm.createDirectory(at: validVersion, withIntermediateDirectories: true)

        let orphanLog = paths.runDir.appendingPathComponent("probe-123-xray.log")
        let keepRunFile = paths.runDir.appendingPathComponent("keep.txt")
        try fm.createDirectory(at: paths.runDir, withIntermediateDirectories: true)
        try Data("stale xray log".utf8).write(to: orphanLog)
        try Data("keep".utf8).write(to: keepRunFile)

        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }

        XCTAssertFalse(fm.fileExists(atPath: orphanInstall.path), "startup recovery must remove orphan .install-* dir")
        XCTAssertTrue(fm.fileExists(atPath: validLock.path), ".install.lock must be preserved")
        XCTAssertTrue(fm.fileExists(atPath: validVersion.path), "valid claude version dir must be preserved")
        XCTAssertFalse(fm.fileExists(atPath: orphanLog.path), "startup recovery must remove orphan run/*-xray.log")
        XCTAssertTrue(fm.fileExists(atPath: keepRunFile.path), "unrelated run/ files must be preserved")
    }

    // MARK: - M-39: restoreAccount enforces trim, 40-char cap, and disk-wide uniqueness

    func testRestoreAccountEnforcesDisplayNameLengthAndUniqueness() async throws {
        let (paths, store) = try makeStoreWithBase()
        _ = try store.create(id: AccountID("alpha")!, displayName: "Alpha",
                             network: .offline, node: nil, secret: nil, probe: nil)

        let manifest = BackupManifest(
            source: .init(appVersion: "0.1.36"),
            account: .init(suggestedID: AccountID("beta")!, displayName: "Beta", cpus: 2, memoryMiB: 2048,
                           network: .offline, fixedNodeLocked: false, clipboardSync: true),
            contents: .init(hasProxySecret: false, hasClaudeState: false, hasBrowserState: false)
        )
        let backupURL = root.appendingPathComponent("alpha.cchbackup")
        try BackupContainer.seal(manifest: manifest, secret: nil, claudeArchiveURL: nil, browserArchiveURL: nil,
                                 passphrase: "test-backup-passphrase", to: backupURL)
        let inspected = try await AccountBackupCoordinator.inspectBackup(
            archiveURL: backupURL, passphrase: "test-backup-passphrase", store: store
        )
        defer { inspected.cleanup() }

        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: " alpha ", targetID: AccountID("beta")!,
                               allowHostDirect: false, restoreBrowserState: false),
                store: store,
                makeRuntime: { AccountRuntime(config: $0, store: store) }
            )
            XCTFail("restoreAccount must reject case-insensitive duplicate display names")
        } catch let error as AccountStore.StoreError {
            guard case .duplicateDisplayName(let dup) = error, dup == "alpha" else {
                return XCTFail("expected duplicateDisplayName, got \(error)")
            }
        }

        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: String(repeating: "x", count: AccountStore.maxDisplayNameLength + 1),
                               targetID: AccountID("beta")!, allowHostDirect: false, restoreBrowserState: false),
                store: store,
                makeRuntime: { AccountRuntime(config: $0, store: store) }
            )
            XCTFail("restoreAccount must reject display names exceeding 40 characters")
        } catch let error as AccountStore.StoreError {
            guard case .displayNameTooLong(AccountStore.maxDisplayNameLength) = error else {
                return XCTFail("expected displayNameTooLong, got \(error)")
            }
        }
        _ = paths
    }

    // MARK: - M-40: ControlServer 0600 permissions, SO_RCVTIMEO, and concurrent reader cap

    private nonisolated static func connectRaw(_ path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RuntimeError("socket") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { close(fd); throw RuntimeError("connect") }
        return fd
    }

    func testControlServerSocketPermissionsReadTimeoutAndReaderCap() async throws {
        let (paths, _) = try makeStoreWithBase()
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }

        let sockDir = root.appendingPathComponent("ctl-dir", isDirectory: true)
        let sock = sockDir.appendingPathComponent("ctl.sock")
        let server = ControlServer(path: sock, model: model, maxConcurrentReaders: 2)
        server.readTimeoutForTesting = 0.08
        try server.start()
        defer { server.stop() }

        var st = stat()
        XCTAssertEqual(lstat(sock.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "control socket must have 0600 permissions")
        var dirSt = stat()
        XCTAssertEqual(lstat(sockDir.path, &dirSt), 0)
        XCTAssertEqual(dirSt.st_mode & 0o777, 0o700, "control socket parent directory must have 0700 permissions")

        // Silent client never sends '\n' -> server closes it via SO_RCVTIMEO (~80 ms).
        let silentClosed = try await Task.detached { () -> Bool in
            let fd = try Self.connectRaw(sock.path)
            defer { close(fd) }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 1500)
            guard ready > 0 else { return false }
            var b: UInt8 = 0
            return Darwin.read(fd, &b, 1) == 0
        }.value
        XCTAssertTrue(silentClosed, "silent client must be closed promptly by SO_RCVTIMEO")

        // Saturate both reader slots, verify 3rd connection is refused. The slots stay taken until the
        // clients close: with a 30 s read timeout only the cap can close the 3rd one this early.
        server.readTimeoutForTesting = 30
        let capEnforced = try await Task.detached { () -> Bool in
            let s1 = try Self.connectRaw(sock.path)
            let s2 = try Self.connectRaw(sock.path)
            defer { close(s1); close(s2) }
            usleep(30_000)
            let s3 = try Self.connectRaw(sock.path)
            defer { close(s3) }
            var pfd = pollfd(fd: s3, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 1500)
            guard ready > 0 else { return false }
            var b: UInt8 = 0
            return Darwin.read(s3, &b, 1) == 0
        }.value
        XCTAssertTrue(capEnforced, "excess concurrent readers beyond cap must be rejected immediately")

        // After silent readers close and slots free up, a normal request succeeds (bounded poll avoids CI jitter).
        let listOK = await Task.detached { () -> Bool in
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                if let fd = try? Self.connectRaw(sock.path) {
                    defer { close(fd) }
                    let line = ControlRequest.list.line()
                    _ = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
                    var buf = [UInt8](repeating: 0, count: 4096)
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    if poll(&pfd, 1, 500) > 0 {
                        let n = Darwin.read(fd, &buf, buf.count)
                        if n > 0, let parsed = ControlResponse.parse(Data(buf.prefix(n))), parsed.ok {
                            return true
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
            return false
        }.value
        XCTAssertTrue(listOK, "server must continue serving after reader slots drain")
    }

    // MARK: - M-40: DiagnosticsExporter atomic same-dir replace preserves existing destination on failure

    func testDiagnosticsExporterAtomicallyReplacesAndNeverPreDeletesOnFailure() throws {
        let (paths, _) = try makeStoreWithBase()
        let exporter = DiagnosticsExporter(
            paths: paths, accounts: [], secretStore: .memory,
            appVersion: "0.1.36", appBuild: "1", routingTable: { "default" }
        )
        let outDir = root.appendingPathComponent("diag-out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let dest = outDir.appendingPathComponent("diag.zip")
        try Data("old-zip-placeholder".utf8).write(to: dest)

        try exporter.export(to: dest)
        let bytes = try Data(contentsOf: dest)
        XCTAssertTrue(bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]), "exported file must be a valid zip archive")
        let entries = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        XCTAssertEqual(entries, ["diag.zip"], "no leftover temp files may remain beside destination")

        // If destination is an existing directory, atomic rename fails WITHOUT deleting it.
        let dirDest = outDir.appendingPathComponent("existing-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: dirDest, withIntermediateDirectories: true)
        let sentinel = dirDest.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)
        XCTAssertThrowsError(try exporter.export(to: dirDest))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path),
                      "failed export must never pre-delete an existing target")
        let afterFailEntries = try FileManager.default.contentsOfDirectory(atPath: outDir.path).sorted()
        XCTAssertEqual(afterFailEntries, ["diag.zip", "existing-dir"], "temp zip must be cleaned up on failure")
    }

    // MARK: - M-41: removeFolder undo is a no-op once the account has been deleted

    func testRemoveFolderUndoIgnoresDeletedRuntime() throws {
        let (paths, store) = try makeStoreWithBase()
        _ = try store.create(id: AccountID("undo-del")!, displayName: "UndoDel",
                             network: .offline, node: nil, secret: nil, probe: nil)
        _ = try store.create(id: AccountID("undo-clash")!, displayName: "UndoClash",
                             network: .offline, node: nil, secret: nil, probe: nil)
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }

        let rt = try XCTUnwrap(model.runtime(AccountID("undo-del")!))
        let extDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-undo-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: extDir) }
        let snap = try FolderPolicy.inspect(extDir.path)
        let folder = FolderPolicy.makeFolder(snap, existing: [])
        try rt.setFolders([folder])

        model.removeFolder(folder, from: rt)
        let undoAction = try XCTUnwrap(model.toast?.undo)
        XCTAssertTrue(rt.config.sharedFolders.isEmpty)

        model.delete(rt)
        XCTAssertNil(model.runtime(rt.id))

        // Invoking stale undo after account deletion must be a safe no-op.
        undoAction()
        XCTAssertTrue(rt.config.sharedFolders.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.configFile(rt.id).path))

        // Undo when a different folder now holds the same shareName shows a distinct clash notice.
        let rt2 = try XCTUnwrap(model.runtime(AccountID("undo-clash")!))
        let dir2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-undo2-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir2) }
        let snap2 = try FolderPolicy.inspect(dir2.path)
        let origFolder = AccountConfig.SharedFolder(id: "orig-id", hostPath: snap.realPath, guestMount: FolderPolicy.guestShareRoot + "/shared", readOnly: false, identity: snap.identity)
        let replacementFolder = AccountConfig.SharedFolder(id: "other-id", hostPath: snap2.realPath, guestMount: FolderPolicy.guestShareRoot + "/SHARED", readOnly: false, identity: snap2.identity)
        try rt2.setFolders([origFolder])
        model.removeFolder(origFolder, from: rt2)
        let clashUndo = try XCTUnwrap(model.toast?.undo)
        try rt2.setFolders([replacementFolder])
        clashUndo()
        XCTAssertEqual(model.toast?.message, "已有同名项目文件夹，未能恢复")
        XCTAssertEqual(rt2.config.sharedFolders, [replacementFolder])
    }

    func testTerminalClipboardUsesMarkedHostPasteboard() throws {
        let (paths, store) = try makeStoreWithBase()
        _ = try store.create(id: AccountID("osc52")!, displayName: "OSC52",
                             network: .offline, node: nil, secret: nil, probe: nil)
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }

        let rt = try XCTUnwrap(model.runtime(AccountID("osc52")!))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.clipboardOAuthCoordinator.hostPasteboard = { board }
        rt.terminal.copyToHost("terminal text")
        let item = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(item.string(forType: .string), "terminal text")
        XCTAssertTrue(item.types.contains(.init("com.cchouse.guest-copy")))
    }
}

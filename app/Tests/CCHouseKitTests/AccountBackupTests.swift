import CCHCore
import CryptoKit
import Virtualization
import XCTest
@testable import CCHouseKit

final class AccountBackupTests: XCTestCase {
    private var root: URL!
    private var store: AccountStore!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/cch-backup-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let media = Data("fake-disk".utf8)
        let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        try media.write(to: paths.baseDisk)
        try media.write(to: paths.baseEFI)
        try BaseManifest(
            version: "13.20261204.1",
            diskID: hash,
            diskSHA256: hash,
            diskSize: UInt64(media.count),
            efiSHA256: hash
        ).encoded().write(to: paths.baseManifest)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func sampleProxyConfig(id: AccountID, network: NetworkMode) -> AccountConfig {
        let proxy: AccountConfig.Proxy? = network == .fixedNode
            ? .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080", keychainRef: AccountConfig.keychainRef(for: id))
            : nil
        return AccountConfig(
            id: id,
            displayName: "Demo",
            macAddress: "02:11:22:33:44:55",
            cpus: 2,
            memoryMiB: 3072,
            network: network,
            proxy: proxy,
            machineIdB64: VZGenericMachineIdentifier().dataRepresentation.base64EncodedString()
        )
    }

    // MARK: - Store & Isolation Invariants

    func testOfflineNetworkOverrideBuildsGatewayNICWithoutNATOrMarker() throws {
        var socks: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_DGRAM, 0, &socks), 0)
        defer { close(socks[0]); close(socks[1]) }

        let id = AccountID("natacc")!
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        try Data(count: 4096).write(to: store.paths.disk(id))
        _ = try VZEFIVariableStore(creatingVariableStoreAt: store.paths.efi(id))
        let hostDirectConfig = sampleProxyConfig(id: id, network: .hostDirect)
        let built = try VMFactory.buildConfiguration(.init(
            config: hostDirectConfig,
            paths: store.paths,
            network: .offline,
            gatewayFD: socks[1],
            displayPixels: CGSize(width: 1280, height: 800),
            consoleLog: root.appendingPathComponent("console.log")
        ))
        try VMFactory.assertIsolation(built.config, mode: .offline)
        let nics = built.config.networkDevices.map(\.attachment)
        XCTAssertEqual(nics.count, 1)
        XCTAssertTrue(nics[0] is VZFileHandleNetworkDeviceAttachment)
        XCTAssertFalse(nics.contains { $0 is VZNATNetworkDeviceAttachment })
        let shareTags = built.config.directorySharingDevices
            .compactMap { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag }
        XCTAssertFalse(shareTags.contains(VMFactory.natMarkerTag))
    }

    @MainActor
    func testOfflineOverrideAndBackupPermitRefuseNodeBinding() throws {
        let id = AccountID("bindblock")!
        let cfg = sampleProxyConfig(id: id, network: .offline)
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(cfg)
        let rt = AccountRuntime(config: cfg, store: store)
        defer { rt.teardown(error: nil) }

        let node = try NodeURI.parse("socks5://192.0.2.10:1080#n").get()
        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080#n")

        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        XCTAssertThrowsError(try rt.applyNewNode(secret: secret, node: node, probe: nil))
        rt.finishOperation(permit)

        _ = rt.beginStartAttempt(mode: .offline, bootLabel: nil, networkOverride: .offline, completion: nil)
        XCTAssertFalse(rt.canApplyNodeBinding)
        XCTAssertThrowsError(try rt.applyNewNode(secret: secret, node: node, probe: nil))
    }

    func testPendingFixedNodeCreateCrashReplayAndLaterBind() throws {
        let id = AccountID("pendingfn")!
        XCTAssertThrowsError(try store.create(
            id: id, displayName: "Blocked", network: .fixedNode,
            node: nil, secret: nil, probe: nil
        )) { error in
            guard case AccountStore.StoreError.missingNode = error else { return XCTFail("\(error)") }
        }

        let created = try store.create(
            id: id, displayName: "Restored", network: .fixedNode,
            node: nil, secret: nil, probe: nil,
            allowPendingFixedNode: true,
            markRestorePending: true,
            restoredFolderNames: ["proj-a", "proj-b"]
        )
        XCTAssertTrue(created.proxy?.isPendingBinding == true)
        XCTAssertTrue(store.isFixedNodeLocked(id))
        XCTAssertNil(try store.secrets.load(id))
        XCTAssertTrue(store.isRestorePending(id))
        XCTAssertEqual(store.restoredFolderNames(id), ["proj-a", "proj-b"])

        try store.clearRestorePending(id)
        XCTAssertFalse(store.isRestorePending(id))
        store.clearRestoredFolderNames(id)
        XCTAssertEqual(store.restoredFolderNames(id), [])

        let node = try NodeURI.parse("socks5://192.0.2.20:1080#bound").get()
        let secret = ProxySecret(exit: "socks5://192.0.2.20:1080#bound")
        var next = created
        next.proxy = AccountStore.proxyBlock(id: id, node: node, secret: secret)
        let bound = try store.bindFixedNode(next, secret: secret)
        XCTAssertEqual(bound.proxy?.isPendingBinding, false)
        XCTAssertEqual(try store.secrets.load(id), secret)
    }

    func testCleanBackupStagingRemovesOrphanDirectories() throws {
        let orphan = try store.prepareBackupStaging(prefix: "export", opID: UUID())
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        store.cleanBackupStaging()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    // MARK: - Coordinator Flows (FakeBackupHost)

    @MainActor
    private final class FakeBackupHost: BackupAccountHost {
        let id: AccountID
        var config: AccountConfig
        var vmState: AccountRuntime.VMState
        var lifecycleRefusal: String? { currentPermit?.kind.status }

        /// When set, permits and restore markers go through the real runtime.
        var runtime: AccountRuntime?
        var currentPermit: AccountTxn.Permit?
        var cancelHandler: (() -> Void)?
        var buildString: String? = "deadbeef"
        var pauseLease = ChromiumPauseLease(token: "lease-1", chromiumVersion: "156.0.8078.114-1~deb13u1", chromiumMajor: 156)
        var attachedShares: [(url: URL?, readOnly: Bool)] = []
        var bootOverrides: [NetworkMode?] = []
        var stopCount = 0
        var stopLeavesVMRunning = false
        var onStop: (() async -> Void)?
        var resumeTokens: [String] = []
        var browserFrozen = false
        var pauseError: Error?
        var pauseRolledBack = false
        var cancelDuringPause = false
        var resumeError: Error?
        var onResume: (() -> Void)?
        var pluginProofError: Error?
        var desktopProofError: Error?
        var desktopInvalidAtCheck: Int?
        var desktopChecks = 0
        var desktopFrozen = false
        var desktopReleased = false
        var releaseDesktopError: Error?
        var onReleaseDesktop: (() -> Void)?
        var detachError: Error?
        var exportSteps: [String] = []
        var execHandler: ([String], URL?) async throws -> Int32 = { _, _ in 0 }
        private(set) var currentShareDir: URL?

        init(config: AccountConfig, vmState: AccountRuntime.VMState) {
            self.id = config.id
            self.config = config
            self.vmState = vmState
        }

        func beginOperation(_ kind: AccountTxn.Kind) -> AccountTxn.Permit? {
            guard currentPermit == nil else { return nil }
            let permit: AccountTxn.Permit
            if let runtime {
                guard let real = runtime.beginOperation(kind) else { return nil }
                permit = real
            } else {
                permit = AccountTxn.Permit(account: id, kind: kind)
            }
            currentPermit = permit
            return permit
        }

        /// Set when the coordinator handed back a permit the runtime keeps for an unconfirmed stop.
        var finishDeferred = false

        func finishOperation(_ permit: AccountTxn.Permit) {
            runtime?.finishOperation(permit)
            // Mirrors AccountRuntime: an unconfirmed stop keeps the permit until VZ settles it.
            if currentPermit == permit, stopLeavesVMRunning, vmState != .stopped {
                finishDeferred = true
                return
            }
            if currentPermit == permit {
                exportSteps.append("finish")
                currentPermit = nil
                cancelHandler = nil
            }
        }

        func registerOperationCancel(_ cancel: (() -> Void)?) {
            cancelHandler = cancel
        }

        func refreshRestoreMarkers() { runtime?.refreshRestoreMarkers() }

        func ensureRunningForBackup(owner: AccountTxn.Permit, bootNetworkOverride: NetworkMode?, bootText: String?) async throws {
            bootOverrides.append(bootNetworkOverride)
            vmState = .running
        }

        func stopForBackup(owner: AccountTxn.Permit) async {
            XCTAssertEqual(currentPermit, owner)
            exportSteps.append("stop")
            stopCount += 1
            await onStop?()
            guard !stopLeavesVMRunning else { return }
            vmState = .stopped
            desktopFrozen = false
            browserFrozen = false
            currentShareDir = nil
        }

        func ensureGuestBuild() async throws -> String? {
            buildString
        }

        func attachTransferShare(_ dir: URL?, readOnly: Bool) async throws {
            exportSteps.append(dir == nil ? "detach" : "attach")
            if dir == nil, let detachError { throw detachError }
            currentShareDir = dir
            attachedShares.append((dir, readOnly))
        }

        func provePluginsQuiescentForExport(owner: AccountTxn.Permit) async throws {
            XCTAssertEqual(currentPermit, owner)
            XCTAssertEqual(owner.kind, .exportBackup)
            XCTAssertNil(currentShareDir)
            exportSteps.append("prove")
            if let pluginProofError { throw pluginProofError }
        }

        func freezeDesktopForExport(owner: AccountTxn.Permit) async throws {
            XCTAssertEqual(currentPermit, owner)
            XCTAssertNil(currentShareDir)
            if let desktopProofError { throw desktopProofError }
            desktopFrozen = true
        }

        func revalidateDesktopForExport(owner: AccountTxn.Permit) async throws {
            XCTAssertEqual(currentPermit, owner)
            XCTAssertTrue(desktopFrozen)
            desktopChecks += 1
            if desktopChecks == desktopInvalidAtCheck { throw AccountBackupCoordinator.BackupError.desktopNotQuiescent }
        }

        func releaseDesktopForExport(owner: AccountTxn.Permit) async throws {
            XCTAssertEqual(currentPermit, owner)
            XCTAssertNil(currentShareDir)
            XCTAssertFalse(browserFrozen)
            exportSteps.append("release-desktop")
            onReleaseDesktop?()
            if let releaseDesktopError { throw releaseDesktopError }
            desktopFrozen = false
            desktopReleased = true
        }

        func chromiumPause(ttlSecs: Int) async throws -> ChromiumPauseLease {
            if cancelDuringPause {
                cancelHandler?()
                try Task.checkCancellation()
            }
            browserFrozen = !pauseRolledBack
            if let pauseError { throw pauseError }
            return pauseLease
        }

        func chromiumResume(leaseToken: String) async throws {
            exportSteps.append("resume")
            resumeTokens.append(leaseToken)
            onResume?()
            if let resumeError { throw resumeError }
            browserFrozen = false
        }

        /// The sweep after an interrupted script, recorded as an export step.
        var onSweep: () async throws -> Int32 = { 0 }

        func execGuest(_ cmd: [String], timeout: TimeInterval) async throws -> Int32 {
            if cmd == LogicalStateScripts.sweepLeftovers {
                XCTAssertNotNil(currentPermit, "sweep must finish before the permit is handed back")
                XCTAssertFalse(Task.isCancelled, "sweep must survive the cancelled operation")
                XCTAssertNil(currentShareDir)
                XCTAssertLessThanOrEqual(timeout, 10)
                exportSteps.append("sweep")
                return try await onSweep()
            }
            return try await execHandler(cmd, currentShareDir)
        }
    }

    private static func writeManifest(in share: URL?) throws {
        let directory = try XCTUnwrap(share)
        let records = try [LogicalStateScripts.claudeArchiveName, LogicalStateScripts.browserArchiveName].map { name in
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { return "-\n" }
            let data = try Data(contentsOf: url)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return "\(data.count) \(digest)\n"
        }
        try Data(records.joined().utf8).write(to: directory.appendingPathComponent(LogicalStateScripts.archiveManifestName))
    }

    private static func runGuestScript(_ command: [String], home: URL) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.environment = ProcessInfo.processInfo.environment.merging(["HOME": home.path]) { _, new in new }
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    @MainActor
    func testArchiveLimitsStopFileAndLinkBeforePublishing() async throws {
        let config = try store.create(id: AccountID("limited")!, displayName: "Limited",
                                      network: .offline, node: nil, secret: nil, probe: nil)
        let destination = root.appendingPathComponent("existing.cchbackup")
        let original = Data("keep".utf8)
        try original.write(to: destination)
        for (code, category, limit) in [
            (LogicalStateScripts.claudeTooLarge, "Claude Code", "4 GiB"),
            (LogicalStateScripts.browserTooLarge, "浏览器", "4 GiB"),
            (LogicalStateScripts.claudeTooMany, "Claude Code", "10 万"),
            (LogicalStateScripts.browserTooMany, "浏览器", "10 万"),
            (LogicalStateScripts.claudeCompressedTooLarge, "Claude Code", "压缩后超过 1 GiB"),
            (LogicalStateScripts.browserCompressedTooLarge, "浏览器", "压缩后超过 1 GiB"),
            (LogicalStateScripts.claudePathTooLong, "Claude Code", "路径过长"),
            (LogicalStateScripts.browserPathTooLong, "浏览器", "路径过长"),
            (LogicalStateScripts.claudeKeepsChanging, "Claude Code", "改名或移动"),
            (LogicalStateScripts.sourceDiskFull, "原环境的磁盘", "空间不足"),
            (LogicalStateScripts.hostDiskFull, "Mac 磁盘", "空间不足"),
        ] {
            for link in [false, true] {
                let host = FakeBackupHost(config: config, vmState: .running)
                host.execHandler = { _, share in
                    let dir = try XCTUnwrap(share)
                    try Data("partial".utf8).write(to: dir.appendingPathComponent("claude-home.tgz.part"))
                    return code
                }
                do {
                    if link {
                        _ = try await AccountBackupCoordinator.exportAccountToLink(
                            host: host, store: store, passphrase: UUID().uuidString, includeProxySecret: false
                        ) { progress in
                            if case .uploading = progress.stage { XCTFail("Unexpected upload") }
                        }
                    } else {
                        try await AccountBackupCoordinator.exportAccount(
                            host: host, store: store, passphrase: UUID().uuidString,
                            includeProxySecret: false, destinationURL: destination)
                    }
                    XCTFail("Published an oversized archive")
                } catch {
                    let message = UserErrorFormatter.message(error)
                    XCTAssertTrue(message.contains(category) && message.contains(limit) && message.contains("重新导出"), message)
                }
                XCTAssertEqual(try Data(contentsOf: destination), original)
                XCTAssertEqual(host.exportSteps, ["prove", "attach", "detach", "resume", "release-desktop", "finish"])
                let files = try FileManager.default.contentsOfDirectory(atPath: store.paths.runDir.path)
                XCTAssertFalse(files.contains { $0.hasPrefix("backup-") })
            }
        }
    }

    @MainActor
    func testPartialExportNeverReplacesExistingDestination() async throws {
        enum Fault: CaseIterable {
            case none, truncatedBrowser, truncatedClaude, corruptClaude, corruptBrowser
            case empty, missing, missingClaude, directory, symlink, unreadable, undeclared
            case missingManifest, malformedManifest, wrongSize, wrongDigest, wrongExit
        }
        let config = try store.create(id: AccountID("fixture")!, displayName: "Fixture",
                                      network: .offline, node: nil, secret: nil, probe: nil)
        let destination = root.appendingPathComponent("existing.cchbackup")
        let key = UUID().uuidString
        let home = root.appendingPathComponent("source")
        let preferences = ".config/chromium/Default/Preferences"
        let prefs = home.appendingPathComponent(preferences)
        try FileManager.default.createDirectory(at: prefs.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: prefs)
        try Data("{}".utf8).write(to: home.appendingPathComponent(".claude.json"))
        var original: Data?
        for fault in Fault.allCases {
            let host = FakeBackupHost(config: config, vmState: .running)
            host.execHandler = { _, share in
                let dir = try XCTUnwrap(share)
                let status = try Self.runGuestScript(LogicalStateScripts.backup(dir: dir.path), home: home)
                XCTAssertEqual(status, 0)
                let cli = dir.appendingPathComponent(LogicalStateScripts.claudeArchiveName)
                let browser = dir.appendingPathComponent(LogicalStateScripts.browserArchiveName)
                let manifest = dir.appendingPathComponent(LogicalStateScripts.archiveManifestName)
                let records = try String(contentsOf: manifest, encoding: .utf8)
                switch fault {
                case .none: break
                case .truncatedBrowser, .truncatedClaude:
                    let target = fault == .truncatedBrowser ? browser : cli
                    let bytes = try Data(contentsOf: target)
                    XCTAssertGreaterThan(bytes.count, 12)
                    try bytes.prefix(12).write(to: target)
                case .corruptClaude, .corruptBrowser:
                    let target = fault == .corruptClaude ? cli : browser
                    var bytes = try Data(contentsOf: target)
                    bytes[0] ^= 1
                    try bytes.write(to: target)
                case .empty: try Data().write(to: browser)
                case .missing: try FileManager.default.removeItem(at: browser)
                case .missingClaude: try FileManager.default.removeItem(at: cli)
                case .directory:
                    try FileManager.default.removeItem(at: browser)
                    try FileManager.default.createDirectory(at: browser, withIntermediateDirectories: false)
                case .symlink:
                    try FileManager.default.removeItem(at: browser)
                    try FileManager.default.createSymbolicLink(at: browser, withDestinationURL: cli)
                case .unreadable: XCTAssertEqual(chmod(browser.path, 0), 0)
                case .undeclared:
                    let first = records.prefix { $0 != "\n" }
                    try Data("\(first)\n-\n".utf8).write(to: manifest)
                case .missingManifest: try FileManager.default.removeItem(at: manifest)
                case .malformedManifest: try Data("\(records)extra".utf8).write(to: manifest)
                case .wrongSize: try Data("1\(records)".utf8).write(to: manifest)
                case .wrongDigest:
                    let digest = String(repeating: "0", count: 64)
                    try Data("\(records.dropLast(65))\(digest)\n".utf8).write(to: manifest)
                case .wrongExit: return LogicalStateScripts.nothingToKeep
                }
                return status
            }
            do {
                try await AccountBackupCoordinator.exportAccount(host: host, store: store, passphrase: key,
                                                                  includeProxySecret: false, destinationURL: destination)
                XCTAssertEqual(fault, .none)
            } catch BackupContainer.Error.ioError {
                XCTAssertEqual(fault, .unreadable)
            } catch AccountBackupCoordinator.BackupError.guestFailed(let reason) {
                XCTAssertNotEqual(fault, .none)
                XCTAssertNotEqual(fault, .unreadable)
                XCTAssertTrue(reason.contains("归档完整"))
            }
            XCTAssertEqual(host.exportSteps, ["prove", "attach", "detach", "resume", "release-desktop", "finish"])
            XCTAssertNil(host.currentShareDir)
            XCTAssertNil(host.currentPermit)
            XCTAssertFalse(host.desktopFrozen)
            XCTAssertFalse(host.browserFrozen)
            let staging = try XCTUnwrap(host.attachedShares.first?.url)
            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
            let bytes = try Data(contentsOf: destination)
            if fault == .none { original = bytes }
            XCTAssertEqual(bytes, original, "\(fault)")
            // Prove recoverability before the faults and again after all byte-for-byte comparisons.
            guard fault == .none || fault == Fault.allCases.last else { continue }
            let inspected = try await AccountBackupCoordinator.inspectBackup(archiveURL: destination, passphrase: key, store: store)
            defer { inspected.cleanup() }
            let restored = root.appendingPathComponent("restore-\(fault)")
            try FileManager.default.createDirectory(at: restored, withIntermediateDirectories: true)
            let command = LogicalStateScripts.restore(dir: inspected.stagingDir.path)
            XCTAssertEqual(try Self.runGuestScript(command, home: restored), 0, "\(fault)")
            for name in [".claude.json", preferences] {
                XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(name)), Data("{}".utf8))
            }
        }
    }

    @MainActor
    func testSingleAndEmptyExportsMatchGuestState() async throws {
        let config = try store.create(id: AccountID("partial")!, displayName: "Partial",
                                      network: .offline, node: nil, secret: nil, probe: nil)
        let key = UUID().uuidString
        let destination = root.appendingPathComponent("single.cchbackup")
        for (claude, browser) in [(false, false), (true, false), (false, true)] {
            let home = root.appendingPathComponent(UUID().uuidString)
            let profile = home.appendingPathComponent(".config/chromium")
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
            if claude { try Data("{}".utf8).write(to: home.appendingPathComponent(".claude.json")) }
            if browser { try Data("{}".utf8).write(to: profile.appendingPathComponent("Local State")) }
            let host = FakeBackupHost(config: config, vmState: .running)
            host.execHandler = { _, share in
                let dir = try XCTUnwrap(share)
                return try Self.runGuestScript(LogicalStateScripts.backup(dir: dir.path), home: home)
            }
            try await AccountBackupCoordinator.exportAccount(host: host, store: store, passphrase: key,
                                                              includeProxySecret: false, destinationURL: destination)
            let inspected = try await AccountBackupCoordinator.inspectBackup(archiveURL: destination, passphrase: key, store: store)
            defer { inspected.cleanup() }
            XCTAssertEqual(inspected.claudeArchiveURL != nil, claude)
            XCTAssertEqual(inspected.browserArchiveURL != nil, browser)
        }
    }

    @MainActor
    func testOnlineExportRequiresDesktopFreezeUntilReadyToPublish() async throws {
        let config = try store.create(id: AccountID("fixture")!, displayName: "Fixture",
                                      network: .offline, node: nil, secret: nil, probe: nil)
        let destination = root.appendingPathComponent("fixture.cchbackup")
        for invalidation in [0, 1, 2, 3, 4] {
            let host = FakeBackupHost(config: config, vmState: .running)
            host.desktopProofError = invalidation == 0 ? AccountBackupCoordinator.BackupError.desktopNotQuiescent : nil
            host.desktopInvalidAtCheck = invalidation
            host.execHandler = { _, directory in
                XCTAssertTrue(host.desktopFrozen)
                XCTAssertEqual(host.desktopChecks, 1)
                let directory = try XCTUnwrap(directory)
                try Data("fixture".utf8).write(to: directory.appendingPathComponent(LogicalStateScripts.claudeArchiveName))
                try Self.writeManifest(in: directory)
                return 0
            }
            let existing = Data("existing".utf8)
            if invalidation >= 3 { try existing.write(to: destination) }
            if invalidation == 4 {
                host.onReleaseDesktop = { [unowned host] in
                    XCTAssertEqual(try? Data(contentsOf: destination), existing)
                    XCTAssertNotNil(host.currentPermit)
                }
            }
            do {
                try await AccountBackupCoordinator.exportAccount(host: host, store: store, passphrase: "fixture passphrase",
                                                                  includeProxySecret: false, destinationURL: destination)
                XCTAssertEqual(invalidation, 4)
                XCTAssertEqual(host.desktopChecks, 3)
                XCTAssertEqual(host.exportSteps, ["prove", "attach", "detach", "resume", "release-desktop", "finish"])
                XCTAssertEqual(host.vmState, .running)
                XCTAssertEqual(try Data(contentsOf: destination).prefix(7), Data("CCHBK01".utf8))
            } catch {
                XCTAssertLessThan(invalidation, 4)
                XCTAssertEqual(error as? AccountBackupCoordinator.BackupError, .desktopNotQuiescent)
                if invalidation < 2 { XCTAssertFalse(host.attachedShares.contains { $0.url != nil }) }
                if invalidation == 3 {
                    XCTAssertEqual(try Data(contentsOf: destination), Data("existing".utf8))
                } else {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
                }
            }
            XCTAssertTrue(host.desktopReleased)
            XCTAssertNil(host.currentPermit)
            XCTAssertNil(host.currentShareDir)
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path)
                .contains { $0.hasPrefix(".cch-backup-") })
        }
    }

    @MainActor
    func testOnlineExportOnlyMountsAfterPluginProof() async throws {
        let config = try store.create(id: AccountID("hello-http")!, displayName: "Hello HTTP",
                                      network: .offline, node: nil, secret: nil, probe: nil)
        let host = FakeBackupHost(config: config, vmState: .running)
        let destination = root.appendingPathComponent("hello-http.cchbackup")
        host.pluginProofError = PluginControlError.busy
        do {
            try await AccountBackupCoordinator.exportAccount(host: host, store: store, passphrase: "fixture passphrase",
                                                              includeProxySecret: false, destinationURL: destination,
                                                              expectedGuestBuild: "deadbeef")
            XCTFail("Export accepted without a stop proof")
        } catch {
            XCTAssertEqual(error as? PluginControlError, .busy)
        }
        XCTAssertEqual(host.exportSteps, ["prove", "resume", "release-desktop", "finish"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    private enum ExportCleanupFault: String, CaseIterable {
        case pause = "未能确认浏览器已暂停，请重试导出"
        case detach = "卸载备份共享目录"
        case resume = "恢复内置浏览器"
        case releaseDesktop = "解除桌面应用冻结"

        var stepsBeforeStop: [String] {
            switch self {
            case .pause: return []
            case .detach: return ["prove", "attach", "detach"]
            case .resume: return ["prove", "attach", "detach", "resume"]
            case .releaseDesktop: return ["prove", "attach", "detach", "resume", "release-desktop"]
            }
        }
    }

    @MainActor
    func testCancelOnlineExportSettlesOutstandingPauseBeforeCleanup() async throws {
        let config = try store.create(id: AccountID("cancelpause")!, displayName: "Cancel",
                                      network: .offline, node: nil, secret: nil, probe: nil)
        let destination = root.appendingPathComponent("cancel.cchbackup")
        for refused in [false, true] {
            let host = FakeBackupHost(config: config, vmState: .running)
            host.cancelDuringPause = true
            if refused {
                host.pauseRolledBack = true
                host.pauseError = GuestChannelError(message: "chromium_export_refused")
            }
            do {
                try await AccountBackupCoordinator.exportAccount(
                    host: host, store: store, passphrase: "correct horse battery staple",
                    includeProxySecret: false, destinationURL: destination, expectedGuestBuild: "deadbeef"
                )
                XCTFail("Cancelled export must not publish a backup")
            } catch {
                XCTAssertTrue(error is CancellationError)
                XCTAssertEqual(host.stopCount, 0)
                XCTAssertEqual(host.resumeTokens, refused ? [] : [host.pauseLease.token])
                XCTAssertTrue(host.desktopReleased)
                XCTAssertFalse(host.browserFrozen)
                XCTAssertTrue(host.attachedShares.isEmpty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            }
        }
    }

    func testPauseFailureDescriptionOnlyIncludesSafeCategory() {
        let untrusted = "guest private detail"
        for (kind, label) in [(GuestChannelError.Kind.disconnected, "disconnected"),
                              (.timedOut, "timedOut"), (.remote, "remote")] {
            let failure = AccountBackupCoordinator.PauseFailure(GuestChannelError(kind: kind, message: untrusted, code: untrusted))
            XCTAssertEqual(String(describing: failure), label)
        }
        XCTAssertEqual(String(describing: AccountBackupCoordinator.PauseFailure(CancellationError())), "cancelled")
        XCTAssertEqual(String(describing: AccountBackupCoordinator.PauseFailure(NSError(domain: untrusted, code: 42))), "unknown")
    }

    @MainActor
    func testOnlyConfirmedBrowserRefusalKeepsOnlineExportRunning() async throws {
        let config = try store.create(id: AccountID("refusal")!, displayName: "Refusal",
                                      network: .offline, node: nil, secret: nil, probe: nil)
        let destination = root.appendingPathComponent("refusal.cchbackup")
        for cause in [GuestChannelError(message: "chromium_export_refused"),
                      GuestChannelError(kind: .timedOut, message: "chromium_export_refused"),
                      GuestChannelError(kind: .disconnected, message: "lost"),
                      GuestChannelError(message: "browser_already_paused")] {
            let confirmed = cause.kind == .remote && cause.message == "chromium_export_refused"
            let host = FakeBackupHost(config: config, vmState: .running)
            host.pauseError = cause
            host.pauseRolledBack = confirmed
            do {
                try await AccountBackupCoordinator.exportAccount(
                    host: host, store: store, passphrase: "correct horse battery staple",
                    includeProxySecret: false, destinationURL: destination, expectedGuestBuild: "deadbeef"
                )
                XCTFail("A failed quit must never publish a backup")
            } catch {
                if confirmed {
                    XCTAssertEqual(error as? AccountBackupCoordinator.BackupError, .browserPauseRefused(cause))
                } else {
                    guard case .exportCleanupFailed(.pauseBrowser, true, let failure) = error as? AccountBackupCoordinator.BackupError
                    else { return XCTFail("Expected an unconfirmed pause") }
                    XCTAssertEqual(failure?.channel, cause)
                    XCTAssertEqual(failure?.typeName, String(reflecting: GuestChannelError.self))
                    XCTAssertEqual(failure?.message, cause.message)
                }
                XCTAssertFalse(error.localizedDescription.contains(cause.message))
                XCTAssertEqual(host.stopCount, confirmed ? 0 : 1)
                XCTAssertEqual(host.desktopReleased, confirmed)
                XCTAssertTrue(host.attachedShares.isEmpty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            }
        }
    }

    @MainActor
    func testOnlineExportStopsBeforeFinishingWhenCleanupFails() async throws {
        let config = try store.create(id: AccountID("cleanup")!, displayName: "Cleanup",
                                      network: .offline, node: nil, secret: nil, probe: nil)
        let destination = root.appendingPathComponent("cleanup.cchbackup")
        let existing = Data("existing backup".utf8)
        for fault in ExportCleanupFault.allCases {
            for extractionFails in [false, true] where fault != .pause || !extractionFails {
                let host = FakeBackupHost(config: config, vmState: .running)
                let injectedError = AccountBackupCoordinator.BackupError.guestFailed("guest fixture")
                switch fault {
                case .pause: host.pauseError = injectedError
                case .detach: host.detachError = injectedError
                case .resume: host.resumeError = injectedError
                case .releaseDesktop: host.releaseDesktopError = injectedError
                }
                host.execHandler = { _, directory in
                    if extractionFails { throw PluginControlError.busy }
                    let directory = try XCTUnwrap(directory)
                    try Data("fixture".utf8).write(to: directory.appendingPathComponent(LogicalStateScripts.claudeArchiveName))
                    try Self.writeManifest(in: directory)
                    return 0
                }
                host.onStop = { [unowned host] in
                    await Task.yield()
                    XCTAssertEqual(host.vmState, .running)
                    XCTAssertTrue(host.desktopFrozen)
                    XCTAssertEqual(host.browserFrozen, fault != .releaseDesktop)
                    XCTAssertEqual(host.currentPermit?.kind, .exportBackup)
                    XCTAssertNil(host.beginOperation(.reset))
                    XCTAssertEqual(try? Data(contentsOf: destination), existing)
                }
                try existing.write(to: destination)
                do {
                    try await AccountBackupCoordinator.exportAccount(host: host, store: store, passphrase: "fixture passphrase",
                                                                      includeProxySecret: false, destinationURL: destination,
                                                                      expectedGuestBuild: "deadbeef")
                    XCTFail("Export accepted an unconfirmed \(fault) result")
                } catch {
                    XCTAssertTrue(error.localizedDescription.contains(fault.rawValue), "\(error)")
                    XCTAssertTrue(error.localizedDescription.contains("环境已关机"), "\(error)")
                }
                XCTAssertEqual(host.exportSteps, fault.stepsBeforeStop + ["stop", "finish"])
                XCTAssertEqual(host.vmState, .stopped)
                XCTAssertFalse(host.desktopFrozen)
                XCTAssertFalse(host.browserFrozen)
                XCTAssertNil(host.currentShareDir)
                XCTAssertNil(host.currentPermit)
                XCTAssertEqual(try Data(contentsOf: destination), existing)
                XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path)
                    .contains { $0.hasPrefix(".cch-backup-") })
            }
        }
    }

    @MainActor
    func testOnlineExportKeepsPermitIfStopIsUnconfirmed() async throws {
        let locked = AccountBackupCoordinator.BackupError.exportCleanupFailed(step: .pauseBrowser, stopped: false)
        XCTAssertFalse(locked.localizedDescription.contains("重试导出"))
        XCTAssertTrue(locked.localizedDescription.contains("仍被锁定"))
        let config = try store.create(id: AccountID("unconfirmed")!, displayName: "Unconfirmed",
                                      network: .offline, node: nil, secret: nil, probe: nil)
        let host = FakeBackupHost(config: config, vmState: .running)
        host.execHandler = { _, share in
            try Self.writeManifest(in: share)
            return LogicalStateScripts.nothingToKeep
        }
        host.resumeError = PluginControlError.busy
        host.stopLeavesVMRunning = true
        let destination = root.appendingPathComponent("unconfirmed.cchbackup")
        do {
            try await AccountBackupCoordinator.exportAccount(host: host, store: store, passphrase: "fixture passphrase",
                                                              includeProxySecret: false, destinationURL: destination)
            XCTFail("Export accepted an unconfirmed shutdown")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("未能确认环境已关机"), "\(error)")
        }
        XCTAssertEqual(host.exportSteps, ["prove", "attach", "detach", "resume", "stop"])
        XCTAssertTrue(host.finishDeferred, "export hands the permit back for the runtime to settle")
        XCTAssertEqual(host.currentPermit?.kind, .exportBackup)
        XCTAssertNil(host.beginOperation(.reset))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    @MainActor
    func testExportStoppedHostDirectBootsOfflineStopsAfterwardAndRoundTripsRestore() async throws {
        let srcID = AccountID("src")!
        let srcCfg = try store.create(
            id: srcID, displayName: "Source", network: .hostDirect,
            node: nil, secret: nil, probe: nil, samePath: true
        )
        let host = FakeBackupHost(config: srcCfg, vmState: .stopped)
        host.execHandler = { _, share in
            let dir = try XCTUnwrap(share)
            try Data("claude-tgz".utf8).write(to: dir.appendingPathComponent(LogicalStateScripts.claudeArchiveName))
            try Data("browser-tgz".utf8).write(to: dir.appendingPathComponent(LogicalStateScripts.browserArchiveName))
            try Self.writeManifest(in: dir)
            return 0
        }

        let dest = root.appendingPathComponent("out.cchbackup")
        try await AccountBackupCoordinator.exportAccount(
            host: host,
            store: store,
            passphrase: "correct horse battery staple",
            includeProxySecret: false,
            destinationURL: dest,
            appVersion: "0.1.9",
            expectedGuestBuild: "deadbeef"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertEqual(host.bootOverrides, [.offline])
        XCTAssertEqual(host.stopCount, 1)
        XCTAssertEqual(host.vmState, .stopped)
        XCTAssertEqual(host.resumeTokens, ["lease-1"])
        XCTAssertNil(host.currentPermit)

        let inspected = try await AccountBackupCoordinator.inspectBackup(
            archiveURL: dest,
            passphrase: "correct horse battery staple",
            store: store
        )
        XCTAssertEqual(inspected.manifest.account.network, .hostDirect)
        XCTAssertTrue(inspected.manifest.account.samePath)
        XCTAssertTrue(inspected.manifest.contents.hasClaudeState)
        XCTAssertTrue(inspected.manifest.contents.hasBrowserState)

        let restoredID = AccountID("restored")!
        var restoreHost: FakeBackupHost?
        let restoredConfig = try await AccountBackupCoordinator.restoreAccount(
            inspected: inspected,
            options: .init(
                displayName: "Restored",
                targetID: restoredID,
                allowHostDirect: false,
                restoreBrowserState: true
            ),
            store: store,
            targetBaseChromiumMajor: 156,
            expectedGuestBuild: "deadbeef",
            makeRuntime: { cfg in
                let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                rt.execHandler = { _, share in
                    XCTAssertNotNil(share)
                    return 0
                }
                restoreHost = rt
                return rt
            }
        )
        XCTAssertEqual(restoredConfig.network, .offline, "host_direct defaults to offline unless opted in")
        XCTAssertTrue(restoredConfig.samePath)
        XCTAssertTrue(try store.load(restoredID).samePath)
        XCTAssertFalse(store.isRestorePending(restoredID))
        XCTAssertEqual(restoreHost?.bootOverrides, [.offline])
        XCTAssertEqual(restoreHost?.stopCount, 1)
        XCTAssertEqual(restoreHost?.attachedShares.first?.readOnly, true)
    }

    @MainActor
    func testExportRejectsStaleGuestBuildAndInvalidatedLeaseWithoutWritingArchive() async throws {
        let srcID = AccountID("stale")!
        let srcCfg = try store.create(
            id: srcID, displayName: "Stale", network: .offline,
            node: nil, secret: nil, probe: nil
        )
        let host = FakeBackupHost(config: srcCfg, vmState: .running)
        host.buildString = "old-commit"

        let dest = root.appendingPathComponent("should-not-exist.cchbackup")
        do {
            try await AccountBackupCoordinator.exportAccount(
                host: host,
                store: store,
                passphrase: "correct horse battery staple",
                includeProxySecret: false,
                destinationURL: dest,
                expectedGuestBuild: "new-commit"
            )
            XCTFail("expected staleGuestService")
        } catch let error as AccountBackupCoordinator.BackupError {
            XCTAssertEqual(error, .staleGuestService)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertEqual(host.stopCount, 0, "running account must stay running when export fails early")

        host.buildString = "new-commit"
        host.execHandler = { _, share in
            try Self.writeManifest(in: share)
            return LogicalStateScripts.nothingToKeep
        }
        host.resumeError = AccountBackupCoordinator.BackupError.leaseInvalidated
        do {
            try await AccountBackupCoordinator.exportAccount(
                host: host,
                store: store,
                passphrase: "correct horse battery staple",
                includeProxySecret: false,
                destinationURL: dest,
                expectedGuestBuild: "new-commit"
            )
            XCTFail("expected an unconfirmed browser resume to stop the VM")
        } catch let error as AccountBackupCoordinator.BackupError {
            XCTAssertEqual(error, .exportCleanupFailed(step: .resumeBrowser, stopped: true))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
    }

    @MainActor
    func testRestoreBlocksChromiumDowngradeUnlessClaudeOnly() async throws {
        let srcID = AccountID("fn")!
        let node = try NodeURI.parse("socks5://192.0.2.30:1080#exit").get()
        let secret = ProxySecret(exit: "socks5://192.0.2.30:1080#exit")
        let srcCfg = try store.create(
            id: srcID, displayName: "Fixed", network: .fixedNode,
            node: node, secret: secret, probe: nil,
            cpus: 4, memoryMiB: 6144
        )
        let host = FakeBackupHost(config: srcCfg, vmState: .running)
        host.pauseLease = .init(token: "t1", chromiumVersion: "156.0.8078.114-1~deb13u1", chromiumMajor: 156)
        host.execHandler = { _, share in
            let dir = try XCTUnwrap(share)
            try Data("c".utf8).write(to: dir.appendingPathComponent(LogicalStateScripts.claudeArchiveName))
            try Data("b".utf8).write(to: dir.appendingPathComponent(LogicalStateScripts.browserArchiveName))
            try Self.writeManifest(in: dir)
            return 0
        }

        let dest = root.appendingPathComponent("fn.cchbackup")
        try await AccountBackupCoordinator.exportAccount(
            host: host,
            store: store,
            passphrase: "passphrase-for-fn",
            includeProxySecret: false,
            destinationURL: dest,
            expectedGuestBuild: "deadbeef"
        )

        let inspected = try await AccountBackupCoordinator.inspectBackup(
            archiveURL: dest,
            passphrase: "passphrase-for-fn",
            store: store
        )
        XCTAssertFalse(inspected.manifest.contents.hasProxySecret)
        XCTAssertNil(inspected.endpointPreview)
        let absentProbe = try await AccountBackupCoordinator.probeRestoreNode(inspected: inspected, store: store)
        XCTAssertNil(absentProbe)

        let targetID = AccountID("fn-restored")!
        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(
                    displayName: "Fixed Restored",
                    targetID: targetID,
                    allowHostDirect: false,
                    restoreBrowserState: true
                ),
                store: store,
                targetBaseChromiumMajor: 155,
                expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in FakeBackupHost(config: cfg, vmState: .stopped) }
            )
            XCTFail("expected chromiumDowngrade")
        } catch let error as AccountBackupCoordinator.BackupError {
            XCTAssertEqual(error, .chromiumDowngrade(sourceMajor: 156, targetMajor: 155))
        }

        // Now opt into Claude-only restore (no proxy secret -> pending locked fixed_node).
        let cfg = try await AccountBackupCoordinator.restoreAccount(
            inspected: inspected,
            options: .init(
                displayName: "Fixed Restored",
                targetID: targetID,
                allowHostDirect: false,
                restoreBrowserState: false
            ),
            store: store,
            targetBaseChromiumMajor: 155,
            expectedGuestBuild: "deadbeef",
            makeRuntime: { cfg in
                let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                rt.execHandler = { _, _ in 0 }
                return rt
            }
        )
        XCTAssertEqual(cfg.network, .fixedNode)
        XCTAssertTrue(cfg.proxy?.isPendingBinding == true)
        XCTAssertTrue(store.isFixedNodeLocked(targetID))
        XCTAssertFalse(store.isRestorePending(targetID))
    }

    @MainActor
    private func makeClaudeOnlyInspectedBackup(source: String, includeBrowser: Bool = false) async throws -> AccountBackupCoordinator.InspectedBackup {
        let srcCfg = try store.create(
            id: AccountID(source)!, displayName: "Src \(source)", network: .offline,
            node: nil, secret: nil, probe: nil
        )
        let host = FakeBackupHost(config: srcCfg, vmState: .running)
        host.execHandler = { _, share in
            let dir = try XCTUnwrap(share)
            try Data("c".utf8).write(to: dir.appendingPathComponent(LogicalStateScripts.claudeArchiveName))
            if includeBrowser {
                try Data("b".utf8).write(to: dir.appendingPathComponent(LogicalStateScripts.browserArchiveName))
            }
            try Self.writeManifest(in: dir)
            return 0
        }
        let dest = root.appendingPathComponent("\(source).cchbackup")
        try await AccountBackupCoordinator.exportAccount(
            host: host,
            store: store,
            passphrase: "passphrase-\(source)",
            includeProxySecret: false,
            destinationURL: dest,
            expectedGuestBuild: "deadbeef"
        )
        return try await AccountBackupCoordinator.inspectBackup(
            archiveURL: dest,
            passphrase: "passphrase-\(source)",
            store: store
        )
    }

    @MainActor
    func testGuestRestoreFailureAfterCreateReportsCreatedAccountAndBlocksRetry() async throws {
        let inspected = try await makeClaudeOnlyInspectedBackup(source: "failsrc")
        let targetID = AccountID("fail-target")!
        var restoreHost: FakeBackupHost?
        let opts = AccountBackupCoordinator.RestoreOptions(
            displayName: "Fail Target", targetID: targetID, allowHostDirect: false, restoreBrowserState: true
        )
        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: opts,
                store: store,
                expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in
                    let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                    rt.execHandler = { _, _ in LogicalStateScripts.verifyFailed }
                    restoreHost = rt
                    return rt
                }
            )
            XCTFail("expected restore failure")
        } catch {
            XCTAssertEqual(
                error as? AccountBackupCoordinator.BackupError,
                .createdButGuestRestoreIncomplete(
                    accountID: targetID, displayName: "Fail Target", cancelled: false,
                    reason: "恢复后登录态完整性校验失败。"
                )
            )
            guard case .accountCreated(let id, let message) = AccountBackupCoordinator.restoreFailureDisposition(for: error) else {
                return XCTFail("post-create failure must not be retryable: \(error)")
            }
            XCTAssertEqual(id, targetID)
            XCTAssertTrue(message.contains("「Fail Target」已创建"), message)
            XCTAssertTrue(message.contains("另建一个环境") && message.contains("再决定是否删除"), message)
        }
        XCTAssertTrue(store.isRestorePending(targetID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inspected.stagingDir.path), "staging must be released")
        XCTAssertEqual(restoreHost?.stopCount, 1)
        XCTAssertNil(restoreHost?.currentPermit)
    }

    @MainActor
    func testGuestRestoreCancellationAfterCreateReportsCreatedAccountAndStopsTempVM() async throws {
        let inspected = try await makeClaudeOnlyInspectedBackup(source: "cancelsrc")
        let targetID = AccountID("cancel-target")!
        var restoreHost: FakeBackupHost?
        let startedExec = expectation(description: "guest restore exec started")
        let task = Task { @MainActor in
            try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: "Cancel Target", targetID: targetID, allowHostDirect: false, restoreBrowserState: true),
                store: store,
                expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in
                    let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                    rt.execHandler = { _, _ in
                        startedExec.fulfill()
                        while !Task.isCancelled {
                            try await Task.sleep(for: .milliseconds(20))
                        }
                        throw CancellationError()
                    }
                    restoreHost = rt
                    return rt
                }
            )
        }
        await fulfillment(of: [startedExec], timeout: 2)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            guard case .createdButGuestRestoreIncomplete(let id, let name, let cancelled, _)? =
                    error as? AccountBackupCoordinator.BackupError else {
                return XCTFail("post-create cancellation must report the created account: \(error)")
            }
            XCTAssertEqual(id, targetID)
            XCTAssertEqual(name, "Cancel Target")
            XCTAssertTrue(cancelled)
            guard case .accountCreated(targetID, let message) = AccountBackupCoordinator.restoreFailureDisposition(for: error) else {
                return XCTFail("post-create cancellation must not go back to retry")
            }
            XCTAssertTrue(message.contains("已取消"), message)
        }
        XCTAssertTrue(store.isRestorePending(targetID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inspected.stagingDir.path), "staging must be released")
        XCTAssertEqual(restoreHost?.vmState, .stopped)
        XCTAssertGreaterThanOrEqual(restoreHost?.stopCount ?? 0, 1)
        XCTAssertNil(restoreHost?.currentPermit)
        XCTAssertEqual(restoreHost?.exportSteps, ["attach", "detach", "sweep", "resume", "stop", "finish"])
    }

    /// guestd answers in English; the user gets a reason and what to do next.
    @MainActor
    func testRestoreFailuresNameTheReasonAndNextStep() async throws {
        enum Step { case pause, script, resume }
        let cases: [(Step, Error, String)] = [
            (.pause, GuestChannelError(message: "chromium processes did not exit"), "没有正常退出"),
            (.pause, GuestChannelError(message: "chromium quit timed out"), "没有正常退出"),
            (.pause, GuestChannelError(message: "chromium respawned during quiesce"), "又重新启动"),
            (.pause, GuestChannelError(message: "browser_already_paused"), "另一项操作占用"),
            (.pause, GuestChannelError(kind: .disconnected, message: "环境连接已断开"), "连接已断开"),
            (.pause, GuestChannelError(kind: .timedOut, message: "环境响应超时"), "没有响应"),
            (.pause, GuestChannelError(message: "some new guest error"), "未知错误"),
            (.script, GuestExec.ExecError.connectionLost("环境命令连接中断"), "连接已断开"),
            (.script, GuestExec.ExecError("spawn failed"), "未知错误"),
            (.script, FrameError.unknownType(9), "无法识别环境返回的数据"),
            (.script, POSIXError(.ENOSPC), "磁盘空间不足"),
            (.resume, GuestChannelError(kind: .disconnected, message: "环境连接已断开"), "连接已断开"),
            (.resume, GuestChannelError(message: "lease_expired_or_invalid"), "暂停已超时"),
        ]
        for (index, (step, failure, expected)) in cases.enumerated() {
            let inspected = try await makeClaudeOnlyInspectedBackup(source: "why\(index)")
            let targetID = AccountID("why-target-\(index)")!
            do {
                _ = try await AccountBackupCoordinator.restoreAccount(
                    inspected: inspected,
                    options: .init(displayName: "Why \(index)", targetID: targetID, allowHostDirect: false, restoreBrowserState: false),
                    store: store, expectedGuestBuild: "deadbeef",
                    makeRuntime: { cfg in
                        let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                        switch step {
                        case .pause: rt.pauseError = failure
                        case .script: rt.execHandler = { _, _ in throw failure }
                        case .resume: rt.execHandler = { _, _ in 0 }; rt.resumeError = failure
                        }
                        return rt
                    })
                XCTFail("expected a failure: \(expected)")
            } catch {
                guard case .accountCreated(targetID, let message) = AccountBackupCoordinator.restoreFailureDisposition(for: error) else {
                    return XCTFail("\(error)")
                }
                XCTAssertTrue(message.contains(expected), message)
                XCTAssertTrue(message.contains("另建一个环境"), message)
                XCTAssertFalse(message.contains("操作未能完成"), message)
                let raw = (failure as? GuestChannelError)?.message ?? String(describing: failure)
                if !raw.contains("环境") { XCTAssertFalse(message.contains(raw), message) }
            }
            XCTAssertTrue(store.isRestorePending(targetID))
        }
        for error in [PluginStoreError.storeUnavailable, DesktopAppError.corruptState] as [Error] {
            guard case .retry(let message?) = AccountBackupCoordinator.restoreFailureDisposition(for: error) else {
                return XCTFail("nothing was created: \(error)")
            }
            XCTAssertTrue(message.contains("未能创建新环境"), message)
        }
    }

    /// Issue #651: the 概览 warning stays away while the restore is running and shows for every unfinished one.
    @MainActor
    func testRestorePendingNoteShowsOnlyOnceTheRestoreHasStopped() async throws {
        enum Outcome: String, CaseIterable { case success, failure, cancelled, stopUnconfirmed }
        for outcome in Outcome.allCases {
            let name = outcome.rawValue.lowercased()
            let inspected = try await makeClaudeOnlyInspectedBackup(source: "\(name)-src")
            let targetID = AccountID("\(name)-note")!
            var runtime: AccountRuntime?
            var stages: [AccountBackupCoordinator.RestoreProgress.Stage] = []
            do {
                _ = try await AccountBackupCoordinator.restoreAccount(
                    inspected: inspected,
                    options: .init(displayName: name, targetID: targetID, allowHostDirect: false, restoreBrowserState: true),
                    store: store,
                    expectedGuestBuild: "deadbeef",
                    makeRuntime: { [store] cfg in
                        let rt = AccountRuntime(config: cfg, store: store!)
                        let host = FakeBackupHost(config: cfg, vmState: .stopped)
                        host.runtime = rt
                        runtime = rt
                        host.execHandler = { [unowned host] _, _ in
                            // App killed here: the next launch reads only what is on disk.
                            let relaunched = AccountRuntime(config: cfg, store: AccountStore(paths: store!.paths))
                            XCTAssertTrue(relaunched.showsRestorePendingNote, name)
                            relaunched.teardown(error: nil)
                            switch outcome {
                            case .success: return 0
                            case .failure, .stopUnconfirmed: return LogicalStateScripts.verifyFailed
                            case .cancelled:
                                host.cancelHandler?()
                                throw CancellationError()
                            }
                        }
                        if outcome == .stopUnconfirmed { host.onStop = { rt.stopWedged = true } }
                        return host
                    },
                    onProgress: { progress in
                        stages.append(progress.stage)
                        guard let runtime else { return }
                        XCTAssertEqual(runtime.showsRestorePendingNote, false, "\(name): \(progress.stage)")
                    }
                )
                XCTAssertEqual(outcome, .success)
            } catch {
                XCTAssertNotEqual(outcome, .success, "\(error)")
            }
            XCTAssertEqual(stages, [.creatingAccount, .bootingOffline, .installingState, .stoppingTempVM], name)
            let rt = try XCTUnwrap(runtime)
            XCTAssertEqual(rt.showsRestorePendingNote, outcome != .success, name)
            XCTAssertEqual(store.isRestorePending(targetID), outcome != .success, name)
            if outcome == .stopUnconfirmed {
                XCTAssertEqual(rt.operation?.kind, .restore, "the permit stays held until the stop is confirmed")
                rt.stopWedged = false
            }
            rt.teardown(error: nil)
            XCTAssertNil(rt.operation, name)
            XCTAssertEqual(rt.showsRestorePendingNote, outcome != .success, name)
        }
    }

    @MainActor
    func testRestoreBusyAfterCreateReportsCreatedAccountAndCleansStaging() async throws {
        let inspected = try await makeClaudeOnlyInspectedBackup(source: "busysrc")
        let targetID = AccountID("busy-target")!
        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: "Busy Target", targetID: targetID, allowHostDirect: false, restoreBrowserState: true),
                store: store,
                expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in
                    let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                    rt.currentPermit = AccountTxn.Permit(account: cfg.id, kind: .restart)
                    return rt
                }
            )
            XCTFail("expected busy failure")
        } catch {
            guard case .accountCreated(targetID, _) = AccountBackupCoordinator.restoreFailureDisposition(for: error) else {
                return XCTFail("busy after create must report the created account: \(error)")
            }
        }
        XCTAssertTrue(store.isRestorePending(targetID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inspected.stagingDir.path), "staging must be released")
    }

    @MainActor
    func testRestoreCancelledBeforeCreateLeavesNoAccount() async throws {
        let inspected = try await makeClaudeOnlyInspectedBackup(source: "precancel")
        let targetID = AccountID("precancel-target")!
        var madeRuntime = false
        let task = Task { @MainActor in
            try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: "Pre Cancel", targetID: targetID, allowHostDirect: false, restoreBrowserState: true),
                store: store,
                expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in
                    madeRuntime = true
                    return FakeBackupHost(config: cfg, vmState: .stopped)
                }
            )
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "pre-create cancel must stay a plain cancellation: \(error)")
            XCTAssertEqual(AccountBackupCoordinator.restoreFailureDisposition(for: error), .retry(message: nil))
        }
        XCTAssertFalse(madeRuntime)
        XCTAssertFalse(store.takenAccountIDs.contains(targetID.rawValue))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.accountDir(targetID).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: inspected.stagingDir.path), "preview must stay usable")
        inspected.cleanup()
    }

    @MainActor
    func testRestoreCancelledDuringLeaseResumeKeepsPendingMarker() async throws {
        let inspected = try await makeClaudeOnlyInspectedBackup(source: "tailsrc")
        let targetID = AccountID("tail-target")!
        var restoreHost: FakeBackupHost?
        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: "Tail Target", targetID: targetID, allowHostDirect: false, restoreBrowserState: true),
                store: store,
                expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in
                    let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                    // Barrier: the operation is cancelled while the guest acknowledges the lease resume.
                    rt.onResume = { [unowned rt] in rt.cancelHandler?() }
                    restoreHost = rt
                    return rt
                }
            )
            XCTFail("expected cancellation at the restore tail")
        } catch {
            guard case .createdButGuestRestoreIncomplete(targetID, _, true, _)? = error as? AccountBackupCoordinator.BackupError else {
                return XCTFail("tail cancellation must report a cancelled, created account: \(error)")
            }
        }
        XCTAssertEqual(restoreHost?.resumeTokens, ["lease-1"])
        XCTAssertTrue(store.isRestorePending(targetID), "cancelled restore must not clear the pending marker")
        XCTAssertFalse(FileManager.default.fileExists(atPath: inspected.stagingDir.path))
    }

    @MainActor
    func testPostCreateDowngradeAndLeaseFailureUseCreatedAccountWording() async throws {
        let inspected = try await makeClaudeOnlyInspectedBackup(source: "wordsrc", includeBrowser: true)
        let downgradeID = AccountID("word-downgrade")!
        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: "Word Downgrade", targetID: downgradeID, allowHostDirect: false, restoreBrowserState: true),
                store: store,
                expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in
                    let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                    rt.pauseLease = ChromiumPauseLease(token: "lease-old", chromiumVersion: "150.0", chromiumMajor: 150)
                    return rt
                }
            )
            XCTFail("expected guest-side downgrade refusal")
        } catch {
            guard case .accountCreated(downgradeID, let message) = AccountBackupCoordinator.restoreFailureDisposition(for: error) else {
                return XCTFail("post-create downgrade must report the created account: \(error)")
            }
            XCTAssertTrue(message.contains("「Word Downgrade」已创建"), message)
            XCTAssertTrue(message.contains("150"), message)
            XCTAssertFalse(message.contains("可改选"), "the preview is gone; must not suggest picking Claude-only: \(message)")
        }

        let inspected2 = try await makeClaudeOnlyInspectedBackup(source: "leasesrc")
        let leaseID = AccountID("word-lease")!
        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected2,
                options: .init(displayName: "Word Lease", targetID: leaseID, allowHostDirect: false, restoreBrowserState: true),
                store: store,
                expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in
                    let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                    rt.resumeError = AccountBackupCoordinator.BackupError.guestFailed("resume failed")
                    return rt
                }
            )
            XCTFail("expected lease resume failure")
        } catch {
            guard case .accountCreated(leaseID, let message) = AccountBackupCoordinator.restoreFailureDisposition(for: error) else {
                return XCTFail("post-create lease failure must report the created account: \(error)")
            }
            XCTAssertTrue(message.contains("「Word Lease」已创建"), message)
            XCTAssertFalse(message.contains("导出"), "restore must not reuse export wording: \(message)")
        }
        XCTAssertTrue(store.isRestorePending(leaseID))

        let inspected3 = try await makeClaudeOnlyInspectedBackup(source: "stalesrc")
        let staleID = AccountID("word-stale")!
        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected3,
                options: .init(displayName: "Word Stale", targetID: staleID, allowHostDirect: false, restoreBrowserState: true),
                store: store,
                expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in
                    let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                    rt.buildString = "stale-build"
                    return rt
                }
            )
            XCTFail("expected stale guest service refusal")
        } catch {
            guard case .accountCreated(staleID, let message) = AccountBackupCoordinator.restoreFailureDisposition(for: error) else {
                return XCTFail("post-create stale guest must report the created account: \(error)")
            }
            XCTAssertTrue(message.contains("「Word Stale」已创建"), message)
            XCTAssertTrue(message.contains("服务版本已过期，未导入登录态"), message)
            XCTAssertFalse(message.contains("导出"), "restore must not reuse export wording: \(message)")
        }
        XCTAssertTrue(store.isRestorePending(staleID))
    }

    @MainActor
    func testInspectCancelledLeavesNoStaging() async throws {
        _ = try await makeClaudeOnlyInspectedBackup(source: "inspsrc").cleanup()
        let dest = root.appendingPathComponent("inspsrc.cchbackup")
        let task = Task { @MainActor in
            try await AccountBackupCoordinator.inspectBackup(archiveURL: dest, passphrase: "passphrase-inspsrc", store: store)
        }
        task.cancel()
        do {
            let inspected = try await task.value
            inspected.cleanup()
            XCTFail("cancelled inspect must not hand staging to the preview")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let runItems = (try? FileManager.default.contentsOfDirectory(atPath: store.paths.runDir.path)) ?? []
        XCTAssertFalse(runItems.contains { $0.hasPrefix(AccountStore.backupStagingPrefix) }, "\(runItems)")
    }

    @MainActor
    func testRestoreFailureBeforeCreateStaysRetryableAndKeepsStaging() async throws {
        let inspected = try await makeClaudeOnlyInspectedBackup(source: "presrc")
        let takenID = AccountID("presrc")!
        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: "Pre", targetID: takenID, allowHostDirect: false, restoreBrowserState: true),
                store: store,
                expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in FakeBackupHost(config: cfg, vmState: .stopped) }
            )
            XCTFail("expected duplicate ID failure")
        } catch {
            XCTAssertEqual(error as? AccountBackupCoordinator.BackupError, .duplicateAccountID(takenID))
            XCTAssertEqual(
                AccountBackupCoordinator.restoreFailureDisposition(for: error),
                .retry(message: AccountBackupCoordinator.BackupError.duplicateAccountID(takenID).description)
            )
        }
        XCTAssertEqual(AccountBackupCoordinator.restoreFailureDisposition(for: CancellationError()), .retry(message: nil))
        XCTAssertTrue(FileManager.default.fileExists(atPath: inspected.stagingDir.path), "preview must stay usable for retry")

        // Retrying from the same preview with a free ID succeeds.
        let retryID = AccountID("pre-retry")!
        let cfg = try await AccountBackupCoordinator.restoreAccount(
            inspected: inspected,
            options: .init(displayName: "Pre Retry", targetID: retryID, allowHostDirect: false, restoreBrowserState: true),
            store: store,
            expectedGuestBuild: "deadbeef",
            makeRuntime: { cfg in FakeBackupHost(config: cfg, vmState: .stopped) }
        )
        XCTAssertEqual(cfg.id, retryID)
        XCTAssertFalse(store.isRestorePending(retryID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inspected.stagingDir.path))
    }

    /// The sweep neither hides the original failure nor runs without a guest to run it in.
    @MainActor
    func testInterruptedOnlineExportSweepsOnceAndKeepsOriginalError() async throws {
        struct Lost: Error {}
        let config = try store.create(id: AccountID("sweeponline")!, displayName: "SweepOnline",
                                      network: .offline, node: nil, secret: nil, probe: nil)
        for stopped in [false, true] {
            let host = FakeBackupHost(config: config, vmState: .running)
            host.execHandler = { [unowned host] _, _ in
                if stopped { host.vmState = .stopped }
                throw Lost()
            }
            host.onSweep = { throw GuestExec.ExecError("sweep failed") }
            do {
                try await AccountBackupCoordinator.exportAccount(
                    host: host, store: store, passphrase: UUID().uuidString, includeProxySecret: false,
                    destinationURL: root.appendingPathComponent("lost.cchbackup"))
                XCTFail("expected the original error")
            } catch {
                XCTAssertTrue(error is Lost, "\(error)")
            }
            XCTAssertEqual(host.exportSteps, ["prove", "attach", "detach", "resume", "release-desktop"]
                + (stopped ? [] : ["sweep"]) + ["finish"])
        }
    }

    /// The guest learns which archives must be there. Losing one keeps the environment marked as unfinished.
    @MainActor
    func testRestoreRequiresEveryChosenArchive() async throws {
        for (index, (hasBrowser, wantsBrowser)) in [(true, true), (true, false), (false, true)].enumerated() {
            let inspected = try await makeClaudeOnlyInspectedBackup(source: "need\(index)", includeBrowser: hasBrowser)
            let targetID = AccountID("need-target-\(index)")!
            var command: [String]?
            do {
                _ = try await AccountBackupCoordinator.restoreAccount(
                    inspected: inspected,
                    options: .init(displayName: "Need \(index)", targetID: targetID, allowHostDirect: false,
                                   restoreBrowserState: wantsBrowser),
                    store: store, expectedGuestBuild: "deadbeef",
                    makeRuntime: { cfg in
                        let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                        rt.execHandler = { cmd, _ in
                            command = cmd
                            return LogicalStateScripts.unsafeArchive
                        }
                        return rt
                    })
                XCTFail("expected a failure")
            } catch {}
            let browser = hasBrowser && wantsBrowser
            XCTAssertEqual(command, LogicalStateScripts.restore(
                dir: AccountBackupCoordinator.guestTransferDir, restoreBrowser: browser,
                requireClaude: true, requireBrowser: browser))
            XCTAssertTrue(store.isRestorePending(targetID))
        }
    }

    /// Leaving the browser out, cancelling or failing keeps the downloaded copy of the link.
    @MainActor
    func testLinkCopyGoesOnlyAfterEverythingWasRestored() async throws {
        let dlStore = BackupLinkDownloadStore(paths: store.paths)
        let linkID = "GuestLink12345678901"
        for (index, (browser, code)) in [(true, 0), (false, 0), (true, LogicalStateScripts.verifyFailed), (true, 0), (true, 0)].enumerated() {
            try dlStore.saveState(.init(linkID: linkID, claimID: "claim"))
            try Data("copy".utf8).write(to: dlStore.completeURL(for: linkID))
            XCTAssertEqual(chmod(dlStore.completeURL(for: linkID).path, 0o600), 0)
            let restored = try XCTUnwrap(dlStore.localCopy(for: linkID))
            // The last run finds a second backup beside the copy.
            if index == 4 { try Data("other".utf8).write(to: dlStore.partURL(for: linkID)) }
            let inspected = try await makeClaudeOnlyInspectedBackup(source: "copy\(index)", includeBrowser: true)
            _ = try? await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: "Copy \(index)", targetID: AccountID("copy-target-\(index)")!,
                               allowHostDirect: false, restoreBrowserState: browser),
                store: store, expectedGuestBuild: "deadbeef", restoredCopy: restored,
                makeRuntime: { cfg in
                    let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                    rt.execHandler = { _, _ in code }
                    // This run is cancelled when only shutting down the temporary boot is left.
                    if index == 3 { rt.onStop = { rt.cancelHandler?() } }
                    return rt
                })
            XCTAssertEqual(store.isRestorePending(AccountID("copy-target-\(index)")!), code != 0)
            XCTAssertEqual(FileManager.default.fileExists(atPath: dlStore.completeURL(for: linkID).path), index != 0)
        }
    }

    /// The disk failed after the file was in place: not a success, and the file stays for checking.
    @MainActor
    func testUnconfirmedSaveIsNotReportedAsSuccess() async throws {
        let config = try store.create(id: AccountID("unsynced")!, displayName: "Unsynced", network: .offline,
                                      node: nil, secret: nil, probe: nil)
        let host = FakeBackupHost(config: config, vmState: .running)
        host.execHandler = { _, share in
            try Self.writeManifest(in: share)
            return LogicalStateScripts.nothingToKeep
        }
        let destination = root.appendingPathComponent("unsynced.cchbackup")
        do {
            try await AccountBackupCoordinator.exportAccount(
                host: host, store: store, passphrase: UUID().uuidString, includeProxySecret: false, destinationURL: destination,
                syncFolder: { _ in throw BackupContainer.Error.unconfirmedSave })
            XCTFail("expected a failure")
        } catch {
            let message = UserErrorFormatter.message(error)
            XCTAssertTrue(message.contains("无法确认是否保存妥当") && message.contains("另存到其他磁盘"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertNil(host.currentPermit)
    }

    /// Uses the real timeout, so a change of its shared wording shows up here.
    @MainActor
    func testScriptTimeoutsNameTheNextStep() async throws {
        func timeOut(_ command: [String], _ share: URL?) async throws -> Int32 {
            try await withCheckedThrowingContinuation { continuation in
                GuestExec().begin(timeout: 0) { continuation.resume(with: $0.map(Int32.init)) }
            }
        }
        let inspected = try await makeClaudeOnlyInspectedBackup(source: "slowsrc")
        let host = FakeBackupHost(config: try store.load(AccountID("slowsrc")!), vmState: .running)
        host.execHandler = timeOut
        let destination = root.appendingPathComponent("slow.cchbackup")
        do {
            try await AccountBackupCoordinator.exportAccount(
                host: host, store: store, passphrase: UUID().uuidString, includeProxySecret: false, destinationURL: destination)
            XCTFail("expected a timeout")
        } catch {
            let message = UserErrorFormatter.message(error)
            XCTAssertTrue(message.contains("超过 10 分钟") && message.contains("没有生成备份") && message.contains("重新导出"), message)
        }
        XCTAssertTrue(host.exportSteps.contains("sweep"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        do {
            _ = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: "Slow Target", targetID: AccountID("slow-target")!, allowHostDirect: false, restoreBrowserState: true),
                store: store, expectedGuestBuild: "deadbeef",
                makeRuntime: { cfg in
                    let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                    rt.execHandler = timeOut
                    return rt
                })
            XCTFail("expected a timeout")
        } catch {
            let message = UserErrorFormatter.message(error)
            XCTAssertTrue(message.contains("超过 10 分钟") && message.contains("用同一份备份重试") && message.contains("另建一个环境"), message)
        }
        XCTAssertTrue(store.isRestorePending(AccountID("slow-target")!))
    }

    /// Also when taking the transfer share away fails afterwards: that is not what the user has to fix.
    @MainActor
    func testRestoreFailureNamesTheCauseAndTheNextStep() async throws {
        let cases: [(Int32, [String])] = [
            (LogicalStateScripts.insufficientSpace, ["新环境的磁盘空间不足", "精简资料并重新导出"]),
            (LogicalStateScripts.unsafeArchive, ["不允许的文件路径或类型", "已拒绝写入", "重新导出"]),
            (LogicalStateScripts.claudeUnreadable, ["读取备份中的Claude Code资料时出错", "用同一份备份重试", "检查 Mac 的磁盘"]),
            (LogicalStateScripts.browserUnreadable, ["读取备份中的浏览器资料时出错", "用同一份备份重试", "检查 Mac 的磁盘"]),
            (LogicalStateScripts.claudeDamaged, ["备份中的Claude Code资料已损坏", "换一份备份"]),
            (LogicalStateScripts.browserDamaged, ["备份中的浏览器资料已损坏", "换一份备份"]),
        ]
        for (code, parts) in cases {
            for detachFails in [false, true] {
                let name = "cause-\(code)-\(detachFails)"
                let inspected = try await makeClaudeOnlyInspectedBackup(source: name)
                var restoreHost: FakeBackupHost?
                do {
                    _ = try await AccountBackupCoordinator.restoreAccount(
                        inspected: inspected,
                        options: .init(displayName: name, targetID: AccountID("target-" + name)!, allowHostDirect: false, restoreBrowserState: true),
                        store: store, expectedGuestBuild: "deadbeef",
                        makeRuntime: { cfg in
                            let rt = FakeBackupHost(config: cfg, vmState: .stopped)
                            rt.execHandler = { _, _ in code }
                            if detachFails { rt.detachError = POSIXError(.EIO) }
                            restoreHost = rt
                            return rt
                        })
                    XCTFail("expected a failure")
                } catch {
                    let message = UserErrorFormatter.message(error)
                    for part in parts + ["从备份另建一个环境", "核对资料无误后，再决定是否删除"] {
                        XCTAssertTrue(message.contains(part), message)
                    }
                }
                XCTAssertEqual(restoreHost?.vmState, .stopped)
                XCTAssertNil(restoreHost?.currentShareDir)
            }
        }
    }

    @MainActor
    func testExportCancellationStopsTempVMAndCleansStagingWithoutDestination() async throws {
        let srcID = AccountID("cancelexp")!
        let srcCfg = try store.create(
            id: srcID, displayName: "CancelExp", network: .offline,
            node: nil, secret: nil, probe: nil
        )
        let host = FakeBackupHost(config: srcCfg, vmState: .stopped)
        let startedExec = expectation(description: "guest exec started")
        host.execHandler = { _, _ in
            startedExec.fulfill()
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CancellationError()
        }

        let dest = root.appendingPathComponent("cancelled-export.cchbackup")
        let task = Task { @MainActor in
            try await AccountBackupCoordinator.exportAccount(
                host: host,
                store: store,
                passphrase: "cancel-passphrase-1",
                includeProxySecret: false,
                destinationURL: dest,
                expectedGuestBuild: "deadbeef"
            )
        }
        await fulfillment(of: [startedExec], timeout: 2)
        task.cancel()
        do {
            try await task.value
            XCTFail("expected cancellation")
        } catch {
            // Expected CancellationError
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertEqual(host.vmState, .stopped)
        XCTAssertGreaterThanOrEqual(host.stopCount, 1)
        XCTAssertNil(host.currentPermit)
        XCTAssertEqual(host.exportSteps, ["attach", "detach", "resume", "sweep", "stop", "finish"])
        let runItems = (try? FileManager.default.contentsOfDirectory(atPath: store.paths.runDir.path)) ?? []
        XCTAssertFalse(runItems.contains { $0.hasPrefix(AccountStore.backupStagingPrefix) })
    }

    @MainActor
    func testRestoreWithSecretAndExplicitHostDirectOptIn() async throws {
        let srcID = AccountID("withsecret")!
        let secret = ProxySecret(exit: "socks5://fixture-user:fixture-password@192.0.2.40:1080#exit")
        let node = try NodeURI.parse(secret.exit).get()
        let srcCfg = try store.create(
            id: srcID, displayName: "WithSecret", network: .fixedNode,
            node: node, secret: secret, probe: nil
        )
        let host = FakeBackupHost(config: srcCfg, vmState: .running)
        host.execHandler = { _, share in
            try Self.writeManifest(in: share)
            return LogicalStateScripts.nothingToKeep
        }
        let destFixed = root.appendingPathComponent("withsecret.cchbackup")
        try await AccountBackupCoordinator.exportAccount(
            host: host, store: store, passphrase: "secret-passphrase-1",
            includeProxySecret: true, destinationURL: destFixed, appVersion: "0.1.11", expectedGuestBuild: "deadbeef"
        )
        let inspectedFixed = try await AccountBackupCoordinator.inspectBackup(
            archiveURL: destFixed, passphrase: "secret-passphrase-1", store: store
        )
        XCTAssertEqual(inspectedFixed.sourceAppVersion, "0.1.11")
        XCTAssertEqual(inspectedFixed.endpointPreview, "SOCKS5 · 192.0.2.40:1080")
        XCTAssertEqual(inspectedFixed.endpointPreview, srcCfg.proxy?.endpointLabel)
        let probe = AccountConfig.Probe(ip: "203.0.113.42", location: "Fixture City", isp: "Fixture ISP", latencyMs: 42,
                                       checkedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let targetFixed = AccountID("restored-fn")!
        let restoredFixed = try await AccountBackupCoordinator.restoreAccount(
            inspected: inspectedFixed,
            options: .init(displayName: "RestoredFN", targetID: targetFixed, allowHostDirect: false, restoreBrowserState: false),
            store: store,
            probe: probe,
            expectedGuestBuild: "deadbeef",
            makeRuntime: { cfg in FakeBackupHost(config: cfg, vmState: .stopped) }
        )
        XCTAssertEqual(restoredFixed.network, .fixedNode)
        XCTAssertEqual(restoredFixed.proxy?.isPendingBinding, false)
        XCTAssertEqual(restoredFixed.proxy?.keychainRef, AccountConfig.keychainRef(for: targetFixed))
        XCTAssertEqual(try store.secrets.load(targetFixed), secret)
        XCTAssertEqual(try store.load(targetFixed).lastProbe, probe)
        let runtime = AccountRuntime(config: restoredFixed, store: store)
        defer { runtime.teardown(error: nil) }
        XCTAssertTrue(AccountBackupCoordinator.duplicateExitIP(probe.ip, in: [runtime]) === runtime)
        XCTAssertNil(AccountBackupCoordinator.duplicateExitIP(probe.ip, in: [runtime], excluding: targetFixed))

        let inspectedSkipped = try await AccountBackupCoordinator.inspectBackup(
            archiveURL: destFixed, passphrase: "secret-passphrase-1", store: store
        )
        let skippedID = AccountID("skipped-node")!
        let skipped = try await AccountBackupCoordinator.restoreAccount(
            inspected: inspectedSkipped,
            options: .init(displayName: "Skipped Node", targetID: skippedID, allowHostDirect: true, restoreBrowserState: false),
            store: store,
            skipBackupNode: true,
            probe: probe,
            makeRuntime: { FakeBackupHost(config: $0, vmState: .stopped) }
        )
        XCTAssertEqual(skipped.network, .fixedNode)
        XCTAssertTrue(skipped.proxy?.isPendingBinding == true)
        XCTAssertTrue(store.isFixedNodeLocked(skippedID))
        XCTAssertNil(try store.load(skippedID).lastProbe)
        XCTAssertNil(try store.secrets.load(skippedID))

        let pendingRuntime = AccountRuntime(config: skipped, store: store)
        defer { pendingRuntime.teardown(error: nil) }
        var startResult: Result<Void, Error>?
        pendingRuntime.start { startResult = $0 }
        guard case .failure(let error) = try XCTUnwrap(startResult) else {
            return XCTFail("Expected pending fixed node to refuse startup")
        }
        XCTAssertTrue(error.localizedDescription.contains("尚未绑定网络"))
        XCTAssertEqual(pendingRuntime.vmState, .stopped)

        // host_direct explicit opt-in stays .hostDirect
        let natID = AccountID("natkeep")!
        let natCfg = try store.create(id: natID, displayName: "NAT", network: .hostDirect, node: nil, secret: nil, probe: nil)
        let natHost = FakeBackupHost(config: natCfg, vmState: .running)
        natHost.execHandler = { _, share in
            try Self.writeManifest(in: share)
            return LogicalStateScripts.nothingToKeep
        }
        let destNat = root.appendingPathComponent("natkeep.cchbackup")
        try await AccountBackupCoordinator.exportAccount(
            host: natHost, store: store, passphrase: "nat-passphrase-1",
            includeProxySecret: false, destinationURL: destNat, expectedGuestBuild: "deadbeef"
        )
        let inspectedNat = try await AccountBackupCoordinator.inspectBackup(
            archiveURL: destNat, passphrase: "nat-passphrase-1", store: store
        )
        let targetNat = AccountID("nat-restored")!
        let restoredNat = try await AccountBackupCoordinator.restoreAccount(
            inspected: inspectedNat,
            options: .init(displayName: "NatRestored", targetID: targetNat, allowHostDirect: true, restoreBrowserState: false),
            store: store,
            expectedGuestBuild: "deadbeef",
            makeRuntime: { cfg in FakeBackupHost(config: cfg, vmState: .stopped) }
        )
        XCTAssertEqual(restoredNat.network, .hostDirect)
    }

    @MainActor
    func testRestoreAcceptsUnderscoreHostsAndScopedIPv6WithoutCredentialLabels() async throws {
        let manifest = BackupManifest(
            source: .init(appVersion: "0.1.11"),
            account: .init(suggestedID: AccountID("source")!, displayName: "Source", cpus: 2, memoryMiB: 3072,
                           network: .fixedNode, fixedNodeLocked: true, clipboardSync: true),
            contents: .init(hasProxySecret: true, hasClaudeState: false, hasBrowserState: false)
        )
        let passphrase = "fixture backup passphrase"
        let cases: [(id: String, exit: String, labelHost: String, preview: Bool)] = [
            ("underscore", "socks5://fixture-user:fixture-password@my_node.example.com:1080", "my_node.example.com", true),
            ("scoped-v6", "socks5://[fe80::1%25en0]:1080", "fe80::1%en0", false),
        ]
        for variant in cases {
            let secret = ProxySecret(exit: variant.exit)
            let backupURL = root.appendingPathComponent("\(variant.id).cchbackup")
            try BackupContainer.seal(manifest: manifest, secret: secret, claudeArchiveURL: nil, browserArchiveURL: nil,
                                     passphrase: passphrase, to: backupURL)
            let inspected = try await AccountBackupCoordinator.inspectBackup(
                archiveURL: backupURL, passphrase: passphrase, store: store
            )
            defer { inspected.cleanup() }

            let id = try XCTUnwrap(AccountID(variant.id))
            let restored = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: "Restored \(variant.id)", targetID: id, allowHostDirect: false, restoreBrowserState: false),
                store: store,
                makeRuntime: { FakeBackupHost(config: $0, vmState: .stopped) }
            )

            let label = "SOCKS5 · \(variant.labelHost):1080"
            XCTAssertEqual(inspected.endpointPreview, variant.preview ? label : nil)
            XCTAssertEqual(restored.proxy?.endpointLabel, label)
            XCTAssertEqual(try store.load(id).proxy?.endpointLabel, label)
            XCTAssertEqual(try store.secrets.load(id), secret)
        }
    }

    func testEndpointPreviewOmitsUUIDAndRejectsCredentialTextInHost() throws {
        let manifest = BackupManifest(
            source: .init(appVersion: "0.1.11"),
            account: .init(suggestedID: AccountID("source")!, displayName: "Source", cpus: 2, memoryMiB: 3072,
                           network: .fixedNode, fixedNodeLocked: true, clipboardSync: true),
            contents: .init(hasProxySecret: true, hasClaudeState: false, hasBrowserState: false)
        )
        let uuid = "00000000-0000-4000-8000-000000000001"
        let privateKey = "fixture-private-key"
        let exit = "vless://\(uuid)@192.0.2.40:443?privateKey=\(privateKey)#fixture"
        let valid = AccountBackupCoordinator.InspectedBackup(
            manifest: manifest, createdAt: Date(), secret: ProxySecret(exit: exit),
            stagingDir: root, claudeArchiveURL: nil, browserArchiveURL: nil
        )
        XCTAssertEqual(valid.endpointPreview, "VLESS · 192.0.2.40:443")

        let vmess = try JSONSerialization.data(withJSONObject: ["id": uuid, "add": exit, "port": 443])
        let malformed = AccountBackupCoordinator.InspectedBackup(
            manifest: manifest, createdAt: Date(), secret: ProxySecret(exit: "vmess://\(vmess.base64EncodedString())"),
            stagingDir: root, claudeArchiveURL: nil, browserArchiveURL: nil
        )
        XCTAssertNil(malformed.endpointPreview)
    }

    @MainActor
    func testRestorePreservesManifestResourcesWithoutTierInference() async throws {
        // Default account creation uses the baseline 2 CPUs / 3072 MiB without any tier parameter.
        let baseline = try store.create(
            id: AccountID("baseline")!, displayName: "Baseline", network: .offline,
            node: nil, secret: nil, probe: nil
        )
        XCTAssertEqual(baseline.cpus, VMResourcePlan.standardCPUs)
        XCTAssertEqual(baseline.memoryMiB, VMResourcePlan.standardMemoryMiB)

        // Restoring legacy 4/6144 and custom 4/4096 backups preserves the exact manifest numbers.
        let cases: [(id: String, cpus: Int, memoryMiB: Int)] = [
            ("legacy-high", 4, 6144),
            ("legacy-custom", 4, 4096),
            ("legacy-low", 2, 3072),
        ]
        for item in cases {
            let manifest = BackupManifest(
                source: .init(appVersion: "0.1.27"),
                account: .init(
                    suggestedID: AccountID(item.id)!, displayName: item.id,
                    cpus: item.cpus, memoryMiB: item.memoryMiB,
                    network: .offline, fixedNodeLocked: false, clipboardSync: true
                ),
                contents: .init(hasProxySecret: false, hasClaudeState: false, hasBrowserState: false)
            )
            let archiveURL = root.appendingPathComponent("\(item.id).cchbackup")
            try BackupContainer.seal(
                manifest: manifest, secret: nil, claudeArchiveURL: nil, browserArchiveURL: nil,
                passphrase: "passphrase-resources", to: archiveURL
            )
            let inspected = try await AccountBackupCoordinator.inspectBackup(
                archiveURL: archiveURL, passphrase: "passphrase-resources", store: store
            )
            defer { inspected.cleanup() }
            let targetID = AccountID(item.id)!
            let restored = try await AccountBackupCoordinator.restoreAccount(
                inspected: inspected,
                options: .init(displayName: item.id, targetID: targetID, allowHostDirect: false, restoreBrowserState: false),
                store: store,
                makeRuntime: { FakeBackupHost(config: $0, vmState: .stopped) }
            )
            XCTAssertEqual(restored.cpus, item.cpus)
            XCTAssertEqual(restored.memoryMiB, item.memoryMiB)
            let reloaded = try store.load(targetID)
            XCTAssertEqual(reloaded.cpus, item.cpus)
            XCTAssertEqual(reloaded.memoryMiB, item.memoryMiB)
        }
    }

    /// SU-7: Committed disk reset must clear `.restore-pending` and `.restored-folders.json`
    /// and refresh runtime markers, while a rolled-back reset before commit must preserve them.
    @MainActor
    func testResetDisksClearsRestoreMarkersOnCommitAndPreservesOnRollback() async throws {
        let id = AccountID("resetmark")!
        let created = try store.create(
            id: id, displayName: "Reset Markers", network: .offline,
            node: nil, secret: nil, probe: nil,
            markRestorePending: true,
            restoredFolderNames: ["proj-a", "proj-b"]
        )
        XCTAssertTrue(store.isRestorePending(id))
        XCTAssertEqual(store.restoredFolderNames(id), ["proj-a", "proj-b"])

        let rt = AccountRuntime(config: created, store: store)
        defer { rt.teardown(error: nil) }
        XCTAssertTrue(rt.restorePending)
        XCTAssertEqual(rt.restoredFolderNames, ["proj-a", "proj-b"])

        // Rollback before commit must NOT remove restore markers.
        let abortPermit = try XCTUnwrap(rt.beginOperation(.reset))
        XCTAssertThrowsError(try store.reset(id, owner: abortPermit) { cp in
            if cp == .beforeConfig { throw RuntimeError("abort before commit") }
        })
        _ = try store.recoverAccount(id, owner: abortPermit)
        rt.finishOperation(abortPermit)
        XCTAssertTrue(store.isRestorePending(id))
        XCTAssertEqual(store.restoredFolderNames(id), ["proj-a", "proj-b"])

        // Committed reset via AccountRuntime.resetDisks must clear both disk files and runtime markers.
        let resetPermit = try XCTUnwrap(rt.beginOperation(.reset))
        defer { rt.finishOperation(resetPermit) }
        try await rt.resetDisks(owner: resetPermit)
        XCTAssertFalse(store.isRestorePending(id))
        XCTAssertEqual(store.restoredFolderNames(id), [])
        XCTAssertFalse(rt.restorePending)
        XCTAssertEqual(rt.restoredFolderNames, [])
    }

    /// SU-8: Cross-machine restore onto a smaller Mac clamps manifest CPU and memory to target
    /// `VMResourcePlan.FrameworkLimits` so the restored account stays bootable.
    @MainActor
    func testRestoreClampsOutOfBoundsManifestResourcesToTargetLimits() async throws {
        let smallLimits = VMResourcePlan.FrameworkLimits(
            minCPUCount: 2,
            maxCPUCount: 8,
            minMemoryBytes: 1024 * 1024 * 1024,
            maxMemoryBytes: 8192 * 1024 * 1024
        )
        XCTAssertEqual(
            AccountBackupCoordinator.resolveRestoreResources(cpus: 16, memoryMiB: 32768, limits: smallLimits).cpus, 8
        )
        XCTAssertEqual(
            AccountBackupCoordinator.resolveRestoreResources(cpus: 16, memoryMiB: 32768, limits: smallLimits).memoryMiB, 8192
        )
        XCTAssertEqual(
            AccountBackupCoordinator.resolveRestoreResources(cpus: 1, memoryMiB: 256, limits: smallLimits).cpus, 2
        )
        XCTAssertEqual(
            AccountBackupCoordinator.resolveRestoreResources(cpus: 1, memoryMiB: 256, limits: smallLimits).memoryMiB, 1024
        )
        XCTAssertEqual(
            AccountBackupCoordinator.resolveRestoreResources(cpus: 4, memoryMiB: 6144, limits: smallLimits).cpus, 4
        )
        XCTAssertEqual(
            AccountBackupCoordinator.resolveRestoreResources(cpus: 4, memoryMiB: 6144, limits: smallLimits).memoryMiB, 6144
        )

        let manifest = BackupManifest(
            source: .init(appVersion: "0.1.34"),
            account: .init(
                suggestedID: AccountID("bigmac")!, displayName: "Big Mac",
                cpus: 16, memoryMiB: 32768,
                network: .offline, fixedNodeLocked: false, clipboardSync: true
            ),
            contents: .init(hasProxySecret: false, hasClaudeState: false, hasBrowserState: false)
        )
        let archiveURL = root.appendingPathComponent("bigmac.cchbackup")
        try BackupContainer.seal(
            manifest: manifest, secret: nil, claudeArchiveURL: nil, browserArchiveURL: nil,
            passphrase: "passphrase-clamp", to: archiveURL
        )
        let inspected = try await AccountBackupCoordinator.inspectBackup(
            archiveURL: archiveURL, passphrase: "passphrase-clamp", store: store
        )
        defer { inspected.cleanup() }
        let targetID = AccountID("smallmac")!
        let restored = try await AccountBackupCoordinator.restoreAccount(
            inspected: inspected,
            options: .init(displayName: "Small Mac", targetID: targetID, allowHostDirect: false, restoreBrowserState: false),
            store: store,
            resourceLimits: smallLimits,
            makeRuntime: { FakeBackupHost(config: $0, vmState: .stopped) }
        )
        XCTAssertEqual(restored.cpus, 8)
        XCTAssertEqual(restored.memoryMiB, 8192)
        let resolvedPlan = try VMResourcePlan.resolve(config: restored, purpose: .standard, limits: smallLimits)
        XCTAssertEqual(resolvedPlan.cpus, 8)
        XCTAssertEqual(resolvedPlan.memoryMiB, 8192)
    }
}

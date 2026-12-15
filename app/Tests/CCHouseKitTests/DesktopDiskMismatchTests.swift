import AppKit
import CCHCore
import CryptoKit
import Foundation
import Virtualization
import XCTest
@testable import CCHouseKit

@MainActor
final class DesktopDiskMismatchTests: XCTestCase {
    private func makeAccountFixture(
        network: NetworkMode = .hostDirect,
        installed: Bool = true,
        writeLedger: Bool = true
    ) throws -> (model: AppModel, root: URL, rt: AccountRuntime, originalRecord: DesktopAppRegistration, originalBytes: Data) {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp/cch-mismatch-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        if writeLedger {
            try FileManager.default.createDirectory(
                at: paths.appsDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let ledger: [String: Any] = [
                "version": 1,
                "serial": 1,
                "payload_sha256": String(repeating: "a", count: 64),
                "issued_at": "2026-01-01T00:00:00Z",
                "revoked": []
            ]
            try FileOps.writeAtomically(
                JSONSerialization.data(withJSONObject: ledger),
                to: paths.appIndexStateFile,
                mode: 0o600
            )
        }

        let id = try XCTUnwrap(AccountID("migrated"))
        let proxy: AccountConfig.Proxy? = network == .fixedNode
            ? .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                    keychainRef: AccountConfig.keychainRef(for: id))
            : nil
        let account = AccountConfig(
            id: id,
            displayName: "Migrated Account",
            macAddress: "02:11:22:33:44:55",
            cpus: 2,
            memoryMiB: 3072,
            network: network,
            proxy: proxy,
            machineIdB64: VZGenericMachineIdentifier().dataRepresentation.base64EncodedString()
        )
        try store.save(account)
        if network == .fixedNode {
            try store.secrets.save(ProxySecret(exit: "socks5://192.0.2.10:1080#n"), for: id)
        }

        let directory = paths.accountDir(id)
        let diskURL = paths.disk(id)
        try Data(count: 4096).write(to: diskURL)
        _ = try VZEFIVariableStore(creatingVariableStoreAt: paths.efi(id))

        let originalDisk = try DesktopDiskIdentity(disk: diskURL)
        var reg = try DesktopAppRegistration.admitDevice(in: directory, root: root, disk: originalDisk)
        if installed {
            reg.apps = [.init(version: "1.0.0", digest: String(repeating: "a", count: 64))]
            try reg.write(in: directory, root: root)
        }
        let regURL = directory.appendingPathComponent(CCHPaths.accountDesktopAppsName)
        let originalBytes = try Data(contentsOf: regURL)

        // Simulate Time Machine restore, migration to a new Mac, or copying the data directory:
        // atomic replacement gives disk.raw a new inode / birth identity while preserving desktop-apps.json.
        try Data(count: 8192).write(to: diskURL, options: .atomic)
        let replacedDisk = try DesktopDiskIdentity(disk: diskURL)
        XCTAssertNotEqual(replacedDisk, originalDisk)

        let model = try AppModel(paths: paths, secrets: store.secrets)
        let rt = try XCTUnwrap(model.runtime(id))
        model.selectedID = id
        return (model, root, rt, reg, originalBytes)
    }

    private func dispose(_ model: AppModel, _ root: URL) {
        model.shutdownControl()
        try? FileManager.default.removeItem(at: root)
    }

    func testDiskMismatchInspectionDistinguishesMismatchFromCorruptionAndPreservesSecurityInvariants() throws {
        let (model, root, rt, originalRecord, originalBytes) = try makeAccountFixture()
        defer { dispose(model, root) }

        let directory = rt.paths.accountDir(rt.id)
        let diskURL = rt.paths.disk(rt.id)
        let regURL = directory.appendingPathComponent(CCHPaths.accountDesktopAppsName)

        // 1. Inspection specifically identifies disk mismatch (not generic unreadable).
        XCTAssertEqual(
            DesktopAppRegistration.inspect(in: directory, disk: diskURL, root: root),
            .diskMismatch(originalRecord)
        )

        let presentation = rt.desktopApps.presentation
        XCTAssertTrue(presentation.diskMismatch)
        XCTAssertFalse(presentation.recordUnreadable)
        XCTAssertNil(presentation.installed)

        // 2. Security invariants: never relax authorization, never auto-resign, never auto-reset.
        let replacedDisk = try DesktopDiskIdentity(disk: diskURL)
        XCTAssertThrowsError(try DesktopAppRegistration.admitDevice(in: directory, root: root, disk: replacedDisk))
        XCTAssertEqual(try Data(contentsOf: regURL), originalBytes, "Mismatch must never rewrite or re-sign registration")
        XCTAssertEqual(
            VMResourcePlan.effectivePurpose(
                requested: .standard,
                desktopMaintenance: false,
                bootNetworkOverride: nil,
                registration: originalRecord,
                disk: replacedDisk
            ),
            .standard,
            "Mismatched registration must not request desktop boot resources"
        )
        XCTAssertEqual(model.visibleTabs, AppModel.Tab.standard)
        XCTAssertEqual(model.visibleTab, .overview)

        // 3. Corrupt JSON still maps to .unreadable (not .diskMismatch).
        try Data("{corrupt".utf8).write(to: regURL, options: .atomic)
        XCTAssertEqual(DesktopAppRegistration.inspect(in: directory, disk: diskURL, root: root), .unreadable)
        rt.desktopApps.refreshRegistration()
        let corruptPresentation = rt.desktopApps.presentation
        XCTAssertFalse(corruptPresentation.diskMismatch)
        XCTAssertTrue(corruptPresentation.recordUnreadable)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.text, "应用状态无法读取")
    }

    func testDiskMismatchRowGuidanceAndBackupScopeForStoppedAndRunningStates() throws {
        let (model, root, rt, _, _) = try makeAccountFixture()
        defer { dispose(model, root) }

        // Stopped state: clear one-sentence reason + shutdown/backup/restore guidance + explicit backup scope + Export action.
        let stoppedRow = try XCTUnwrap(model.desktopRow(for: rt))
        XCTAssertTrue(stoppedRow.spec.red)
        XCTAssertEqual(stoppedRow.spec.open, .disabled)
        XCTAssertEqual(stoppedRow.spec.exit, .hidden)
        XCTAssertEqual(stoppedRow.spec.text, DesktopAppUX.diskMismatch)
        XCTAssertTrue(stoppedRow.spec.text.contains("磁盘"))
        XCTAssertTrue(stoppedRow.spec.text.contains("关机"))
        XCTAssertTrue(stoppedRow.spec.text.contains("导出备份"))
        XCTAssertTrue(stoppedRow.spec.text.contains("恢复到新环境"))

        let scopeNote = try XCTUnwrap(stoppedRow.spec.note)
        XCTAssertEqual(scopeNote, DesktopAppUX.diskMismatchScope)
        XCTAssertTrue(scopeNote.contains("登录状态"))
        XCTAssertTrue(scopeNote.contains("配置"))
        XCTAssertTrue(scopeNote.contains("桌面应用"))
        XCTAssertTrue(scopeNote.contains("不包含"))

        XCTAssertEqual(stoppedRow.spec.remedy, .exportBackup)
        XCTAssertNil(DesktopAppUX.exportRefusal(
            runningVM: false, installed: false, active: false, canExit: false,
            hasControl: false, stopUnverified: false, diskMismatch: true
        ))

        // Export sheet scope note explicitly states coverage for both normal and fixed-node accounts.
        let plainExportNote = DesktopAppUX.diskMismatchExportNote(includesNodeSecret: false)
        XCTAssertTrue(plainExportNote.contains("登录状态"))
        XCTAssertTrue(plainExportNote.contains("配置"))
        XCTAssertTrue(plainExportNote.contains("桌面应用"))
        XCTAssertTrue(plainExportNote.contains("不包含"))
        let fixedExportNote = DesktopAppUX.diskMismatchExportNote(includesNodeSecret: true)
        XCTAssertTrue(fixedExportNote.contains("含加密的网络凭据"))
        XCTAssertTrue(fixedExportNote.contains("桌面应用"))
        XCTAssertTrue(fixedExportNote.contains("不包含"))

        // Running state: guides user to shut down first and blocks online export.
        let vm = rt.beginStartAttempt(mode: .hostDirect, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        let runningRow = try XCTUnwrap(model.desktopRow(for: rt))
        XCTAssertEqual(runningRow.spec.text, DesktopAppUX.diskMismatch)
        XCTAssertEqual(runningRow.spec.note, DesktopAppUX.diskMismatchScope)
        XCTAssertEqual(runningRow.spec.open, .disabled)
        XCTAssertEqual(runningRow.spec.remedy, .shutdown)

        let onlineRefusal = DesktopAppUX.exportRefusal(
            runningVM: true, installed: false, active: false, canExit: false,
            hasControl: false, stopUnverified: false, diskMismatch: true
        )
        XCTAssertEqual(onlineRefusal, DesktopAppUX.diskMismatchOnlineExportRefusal)
        XCTAssertTrue(onlineRefusal?.contains("关机") == true)
    }

    func testCopiedSingleAccountWithoutGlobalLedgerStillGuidesShutdownAndExport() throws {
        let (model, root, rt, _, _) = try makeAccountFixture(writeLedger: false)
        defer { dispose(model, root) }

        XCTAssertNil(model.store.desktopCatalog.revocations)
        let row = try XCTUnwrap(model.desktopRow(for: rt))
        XCTAssertEqual(row.spec.text, DesktopAppUX.diskMismatch)
        XCTAssertEqual(row.spec.note, DesktopAppUX.diskMismatchScope)
        XCTAssertEqual(row.spec.open, .disabled)
        XCTAssertEqual(row.spec.remedy, .exportBackup)

        // Guided path from stopped row opens the export backup sheet without mutating state.
        XCTAssertTrue(model.presentGlobalSheet(.exportBackup(rt)))
        if case .exportBackup(let target)? = model.sheet {
            XCTAssertTrue(target === rt)
        } else {
            XCTFail("Expected exportBackup sheet, got \(String(describing: model.sheet))")
        }
    }

    func testOfflineExportSucceedsInDiskMismatchStateWithoutResigningRegistration() async throws {
        let (model, root, rt, originalRecord, originalBytes) = try makeAccountFixture(network: .fixedNode, installed: true)
        defer { dispose(model, root) }

        let directory = rt.paths.accountDir(rt.id)
        let diskURL = rt.paths.disk(rt.id)
        let regURL = directory.appendingPathComponent(CCHPaths.accountDesktopAppsName)

        // Confirm offline VM configuration builds cleanly with desktop device unauthorized under disk mismatch.
        var socks: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_DGRAM, 0, &socks), 0)
        defer { close(socks[0]); close(socks[1]) }
        let built = try VMFactory.buildConfiguration(.init(
            config: rt.config,
            paths: rt.paths,
            network: .offline,
            gatewayFD: socks[1],
            displayPixels: CGSize(width: 1280, height: 800),
            consoleLog: root.appendingPathComponent("console.log"),
            desktopDeviceAuthorized: false
        ))
        let tags = built.config.directorySharingDevices
            .compactMap { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag }
        XCTAssertFalse(tags.contains(VMFactory.desktopTag))
        XCTAssertNil(built.desktopShareRoot)

        // End-to-end offline export on the stopped, disk-mismatched account.
        let host = StoppedMismatchBackupHost(config: rt.config)
        let dest = root.appendingPathComponent("migrated-offline.cchbackup")
        try await AccountBackupCoordinator.exportAccount(
            host: host,
            store: model.store,
            passphrase: "correct-horse-battery-staple",
            includeProxySecret: true,
            destinationURL: dest,
            appVersion: "0.1.30",
            expectedGuestBuild: "deadbeef"
        )

        XCTAssertEqual(host.bootOverrides, [.offline])
        XCTAssertEqual(host.stopCount, 1)
        XCTAssertEqual(host.desktopFreezeCalls, 0, "Offline export must not require desktop online freeze")
        XCTAssertEqual(host.desktopRevalidateCalls, 0)
        XCTAssertEqual(host.desktopReleaseCalls, 0)
        XCTAssertNil(host.currentPermit)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))

        // Verify the exported backup decrypts cleanly with login state & proxy secret.
        let inspectDir = root.appendingPathComponent("inspect")
        try FileManager.default.createDirectory(at: inspectDir, withIntermediateDirectories: true)
        let opened = try BackupContainer.open(
            at: dest,
            passphrase: "correct-horse-battery-staple",
            stagingDirectory: inspectDir
        )
        XCTAssertEqual(opened.manifest.account.displayName, "Migrated Account")
        XCTAssertEqual(opened.secret?.exit, "socks5://192.0.2.10:1080#n")
        XCTAssertNotNil(opened.claudeArchiveURL)
        XCTAssertNotNil(opened.browserArchiveURL)

        // Security invariant: offline export never re-signs, deletes, or mutates desktop-apps.json.
        XCTAssertEqual(try Data(contentsOf: regURL), originalBytes)
        XCTAssertEqual(
            DesktopAppRegistration.inspect(in: directory, disk: diskURL, root: root),
            .diskMismatch(originalRecord)
        )
    }
}

@MainActor
private final class StoppedMismatchBackupHost: BackupAccountHost {
    let id: AccountID
    var config: AccountConfig
    var vmState: AccountRuntime.VMState = .stopped
    var lifecycleRefusal: String? { currentPermit?.kind.status }

    var currentPermit: AccountTxn.Permit?
    var bootOverrides: [NetworkMode?] = []
    var stopCount = 0
    var desktopFreezeCalls = 0
    var desktopRevalidateCalls = 0
    var desktopReleaseCalls = 0
    private var shareDir: URL?

    init(config: AccountConfig) {
        self.id = config.id
        self.config = config
    }

    func beginOperation(_ kind: AccountTxn.Kind) -> AccountTxn.Permit? {
        guard currentPermit == nil else { return nil }
        let permit = AccountTxn.Permit(account: id, kind: kind)
        currentPermit = permit
        return permit
    }

    func finishOperation(_ permit: AccountTxn.Permit) {
        if currentPermit == permit { currentPermit = nil }
    }

    func registerOperationCancel(_ cancel: (() -> Void)?) {}
    func refreshRestoreMarkers() {}

    func ensureRunningForBackup(owner: AccountTxn.Permit, bootNetworkOverride: NetworkMode?, bootText: String?) async throws {
        bootOverrides.append(bootNetworkOverride)
        vmState = .running
    }

    func stopForBackup(owner: AccountTxn.Permit) async {
        stopCount += 1
        vmState = .stopped
        shareDir = nil
    }

    func provePluginsQuiescentForExport(owner: AccountTxn.Permit) async throws {}

    func freezeDesktopForExport(owner: AccountTxn.Permit) async throws {
        desktopFreezeCalls += 1
        throw AccountBackupCoordinator.BackupError.desktopNotQuiescent
    }

    func revalidateDesktopForExport(owner: AccountTxn.Permit) async throws {
        desktopRevalidateCalls += 1
        throw AccountBackupCoordinator.BackupError.desktopNotQuiescent
    }

    func releaseDesktopForExport(owner: AccountTxn.Permit) async throws {
        desktopReleaseCalls += 1
    }

    func ensureGuestBuild() async throws -> String? { "deadbeef" }

    func attachTransferShare(_ dir: URL?, readOnly: Bool) async throws {
        shareDir = dir
    }

    func chromiumPause(ttlSecs: Int) async throws -> ChromiumPauseLease {
        .init(token: "lease-mismatch", chromiumVersion: "156.0.8078.114-1~deb13u1", chromiumMajor: 156)
    }

    func chromiumResume(leaseToken: String) async throws {}

    func execGuest(_ cmd: [String], timeout: TimeInterval) async throws -> Int32 {
        guard let dir = shareDir else { return 1 }
        let claude = Data("claude-state-archive".utf8)
        let browser = Data("browser-state-archive".utf8)
        try claude.write(to: dir.appendingPathComponent(LogicalStateScripts.claudeArchiveName))
        try browser.write(to: dir.appendingPathComponent(LogicalStateScripts.browserArchiveName))
        let claudeHash = SHA256.hash(data: claude).map { String(format: "%02x", $0) }.joined()
        let browserHash = SHA256.hash(data: browser).map { String(format: "%02x", $0) }.joined()
        let manifest = "\(claude.count) \(claudeHash)\n\(browser.count) \(browserHash)\n"
        try Data(manifest.utf8).write(to: dir.appendingPathComponent(LogicalStateScripts.archiveManifestName))
        return 0
    }
}

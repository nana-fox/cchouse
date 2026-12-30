import AppKit
import CCHCore
import CryptoKit
import Foundation
import Virtualization
import XCTest
@testable import CCHouseKit

extension DesktopAppRegistration {
    /// Encode exactly the released JSON, with a different mount number and no extended attributes.
    func writeRenumberedLegacy(to file: URL) throws {
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any])
        var identity = try XCTUnwrap(fields["disk_file_identity"] as? [String: Any])
        identity["device"] = disk.device &+ 1
        fields["disk_file_identity"] = identity
        try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: fields), to: file, mode: 0o600)
    }
}

/// Synthetic registrations on real temporary files. Only the old mount number is simulated.
enum MaintenanceRegistrationSample: CaseIterable {
    case legacyEmpty, legacyInstalled, movedEmpty, movedInstalled
    case absent, sameVolume, replaced, corrupt, pending, movedPending

    var admitsMaintenance: Bool {
        switch self {
        case .legacyEmpty, .legacyInstalled, .absent, .sameVolume: true
        default: false
        }
    }

    var canRequestGrant: Bool { self == .movedEmpty || self == .movedInstalled }

    @MainActor
    func prepare(_ rt: AccountRuntime) throws {
        let paths = rt.paths, dir = paths.accountDir(rt.id), disk = paths.disk(rt.id)
        let file = paths.accountDesktopAppsFile(rt.id)
        defer { rt.desktopApps.refreshRegistration() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        guard self != .absent else { return }
        let live = try DesktopDiskIdentity(disk: disk)
        let uuid = try XCTUnwrap(live.volume).uuidString
        var record = DesktopAppRegistration(disk: live, neverAdmitted: self == .legacyEmpty || self == .movedEmpty)
        if self == .legacyInstalled || self == .movedInstalled {
            record.apps = [.init(version: "1.0.0", digest: String(repeating: "a", count: 64))]
        }
        if self == .pending || self == .movedPending {
            record.pending = .init(jobID: DesktopGuest.newID(), kind: .install)
        }
        switch self {
        case .absent: break
        case .legacyEmpty, .legacyInstalled:
            record.disk.volume = nil
            try record.write(in: dir, root: paths.root)
        case .movedEmpty, .movedInstalled, .movedPending, .sameVolume:
            try record.writeRenumberedLegacy(to: file)
            if self == .sameVolume {
                XCTAssertEqual(setxattr(file.path, "com.cchouse.disk-volume-uuid", uuid, uuid.utf8.count, 0, 0), 0)
            }
        case .corrupt:
            try FileOps.writeAtomically(Data("{".utf8), to: file, mode: 0o600)
        case .pending, .replaced:
            try record.write(in: dir, root: paths.root)
            if self == .replaced {
                try Data("replacement".utf8).write(to: disk, options: .atomic)
                XCTAssertNotEqual(try DesktopDiskIdentity(disk: disk), live)
            }
        }
    }
}

@MainActor
final class DesktopDiskMismatchTests: XCTestCase {
    private func makeAccountFixture(
        network: NetworkMode = .hostDirect,
        installed: Bool = true,
        legacy: Bool? = nil,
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
        if let renumber = legacy {
            if renumber { try reg.writeRenumberedLegacy(to: regURL) }
            else { XCTAssertEqual(removexattr(regURL.path, "com.cchouse.disk-volume-uuid", 0), 0) }
        } else {
            // Atomic replacement while preserving the original registration.
            try Data(count: 8192).write(to: diskURL, options: .atomic)
            XCTAssertNotEqual(try DesktopDiskIdentity(disk: diskURL), originalDisk)
        }
        let originalBytes = try Data(contentsOf: regURL)
        let model = try AppModel(paths: paths, secrets: store.secrets)
        let rt = try XCTUnwrap(model.runtime(id))
        model.selectedID = id
        return (model, root, rt, reg, originalBytes)
    }

    private func dispose(_ model: AppModel, _ root: URL) {
        model.shutdownControl()
        try? FileManager.default.removeItem(at: root)
    }

    func testLegacyStartupBackfillsBeforeAnyBoot() throws {
        let (model, root, rt, record, _) = try makeAccountFixture(legacy: false)
        defer { dispose(model, root) }
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertEqual(getxattr(rt.paths.accountDesktopAppsFile(rt.id).path, "com.cchouse.disk-volume-uuid", nil, 0, 0, 0), 36)
        XCTAssertEqual(try DesktopAppRegistration.read(in: rt.paths.accountDir(rt.id)), record)
    }

    func testLegacyStoppedAuthorizationRetainsDesktopResources() async throws {
        let (model, root, rt, old, bytes) = try makeAccountFixture(legacy: true)
        defer { dispose(model, root) }
        let file = rt.paths.accountDesktopAppsFile(rt.id)
        let artifacts = model.store.desktopCatalog.artifacts
        await model.store.desktopCatalog.startupSweep?.value
        _ = try DesktopArtifactStore.prepareShare(in: rt.paths)
        let cached = rt.paths.appSHA256Dir.appendingPathComponent(old.apps[0].digest)
        try FileManager.default.createDirectory(at: cached, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let orphan = rt.paths.appSHA256Dir.appendingPathComponent(String(repeating: "b", count: 64))
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(try artifacts.reclaimOrphanBundles(), [orphan.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cached.path))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let remedy = try XCTUnwrap(model.desktopRow(for: rt)?.spec.remedy)
        XCTAssertEqual(remedy.title, "打开")
        model.performDesktopRemedy(remedy, for: rt)
        guard case .desktopGrant(let prompt) = model.dialog else { return XCTFail("missing confirmation") }
        model.dialog = nil
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(prompt.confirm, "允许并打开")
        var plans = [VMResourcePlan]()
        rt.hostMemoryPressure = { .normal }
        rt.onStartVMForTesting = { plan, _, completion in
            plans.append(plan)
            completion?(.failure(CancellationError()))
            return true
        }
        model.acceptDesktopGrant(prompt)
        for _ in 0..<100 where plans.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let fresh = try XCTUnwrap(DesktopAppRegistration.read(in: rt.paths.accountDir(rt.id)))
        XCTAssertEqual(fresh.accountInstance, old.accountInstance)
        XCTAssertNotEqual(fresh.diskGeneration, old.diskGeneration)
        XCTAssertEqual(fresh.apps, old.apps)
        XCTAssertFalse(fresh.neverAdmitted)
        XCTAssertNil(fresh.pending)
        XCTAssertEqual(fresh.disk, old.disk)
        XCTAssertEqual(getxattr(file.path, "com.cchouse.disk-volume-uuid", nil, 0, 0, 0), 36)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertNil(rt.operation)
        XCTAssertThrowsError(try rt.authorizeDesktop(prompt.grant))
        XCTAssertEqual(model.store.prepareDesktopRegistration(rt.id), .matched(fresh))
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(try artifacts.reclaimOrphanBundles(), [orphan.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cached.path))
        XCTAssertNil(model.dialog)
        XCTAssertEqual(plans, [.init(cpus: 4, memoryMiB: 6144)])
    }

    func testLegacyRunningAuthorizationWaitsForStop() throws {
        let (model, root, rt, old, bytes) = try makeAccountFixture(legacy: true)
        defer { dispose(model, root) }
        let file = rt.paths.accountDesktopAppsFile(rt.id)
        rt.vmState = .running
        let remedy = try XCTUnwrap(model.desktopRow(for: rt)?.spec.remedy)
        XCTAssertEqual(remedy.title, "打开")
        model.performDesktopRemedy(remedy, for: rt)
        guard case .desktopGrant(let prompt) = model.dialog else { return XCTFail("missing confirmation") }
        model.dialog = nil
        XCTAssertEqual(prompt.confirm, "下次关机后启用")
        model.acceptDesktopGrant(prompt)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.text, "已安排，下次关机后启用")
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(rt.desktopApps.presentation.diskMismatch)
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        XCTAssertFalse(rt.desktopApps.backupProofStillBound(permit))
        rt.finishOperation(permit)
        rt.teardown(error: nil)
        XCTAssertNil(rt.deferredDesktopGrant)
        XCTAssertEqual(rt.desktopApps.presentation.installed, old.apps.first)
        XCTAssertNotEqual(try DesktopAppRegistration.read(in: rt.paths.accountDir(rt.id))?.diskGeneration, old.diskGeneration)
    }

    func testLowSpaceStartPromptsOnlyForDiskRisk() throws {
        let (model, root, rt, _, bytes) = try makeAccountFixture(legacy: true)
        defer { dispose(model, root) }
        model.store.availableBytes = { _ in 1 << 30 }
        rt.hostMemoryPressure = { .normal }
        var boots = [VMBootPurpose]()
        rt.onStartVMForTesting = { _, purpose, _ in boots.append(purpose); return true }
        model.powerToggle(rt)
        guard case .lowDiskSpaceStart(let target, _, let action) = model.dialog else { return XCTFail("missing risk prompt") }
        XCTAssertTrue(boots.isEmpty)
        model.confirmLowDiskSpaceStart(target, action: action)
        model.dialog = nil
        XCTAssertEqual(boots, [.standard])
        XCTAssertEqual(try Data(contentsOf: rt.paths.accountDesktopAppsFile(rt.id)), bytes)
    }

    func testOnlyExplicitOpenCanGrantDuringConcurrentStart() throws {
        let (model, root, rt, _, bytes) = try makeAccountFixture(legacy: true)
        defer { dispose(model, root) }
        let file = rt.paths.accountDesktopAppsFile(rt.id)
        var purposes = [VMBootPurpose]()
        rt.hostMemoryPressure = { .normal }
        rt.onStartVMForTesting = { _, purpose, _ in purposes.append(purpose); return true }
        model.powerToggle(rt)
        XCTAssertNil(model.dialog)
        XCTAssertEqual(purposes, [.standard])
        model.performDesktopRemedy(.grantDesktop, for: rt)
        guard case .desktopGrant(let second) = model.dialog else { return XCTFail("missing grant") }
        // Noninteractive start while the alert is open.
        rt.start(bootPurpose: .desktopApp)
        XCTAssertEqual(purposes, [.standard, .standard])
        rt.vmState = .starting
        model.dialog = nil
        model.acceptDesktopGrant(second)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        rt.vmState = .running
        rt.onStopForTesting = { $0() }
        XCTAssertTrue(rt.runStoppedOperation(.restart, onFailure: { _ in XCTFail() }) { _ in rt.start() })
        XCTAssertEqual(purposes, [.standard, .standard, .desktopApp])
        XCTAssertNil(rt.deferredDesktopGrant)
    }

    func testScheduledGrantCannotLaunchAfterConcurrentStop() throws {
        let (model, root, rt, _, _) = try makeAccountFixture(legacy: true)
        defer { dispose(model, root) }
        rt.vmState = .running
        model.performDesktopRemedy(.grantDesktop, for: rt)
        guard case .desktopGrant(let prompt) = model.dialog else { return XCTFail("missing grant") }
        rt.vmState = .stopped
        model.dialog = nil
        model.acceptDesktopGrant(prompt)
        XCTAssertNotNil(rt.desktopApps.presentation.installed)
        XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)])
        XCTAssertNil(model.dialog)
    }

    func testExplicitOpenStillChecksLowSpaceAfterPermission() async throws {
        let (model, root, rt, _, _) = try makeAccountFixture(legacy: true)
        defer { dispose(model, root) }
        model.store.availableBytes = { _ in 1 << 30 }
        model.performDesktopRemedy(.grantDesktop, for: rt)
        guard case .desktopGrant(let prompt) = model.dialog else { return XCTFail("missing grant") }
        model.acceptDesktopGrant(prompt)
        model.dialog = nil
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        guard case .lowDiskSpaceStart(_, _, .desktop) = model.dialog else { return XCTFail("missing risk prompt") }
        XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)])
        XCTAssertNotNil(rt.desktopApps.presentation.installed)
    }

    func testDeferredGrantAtFixedNodeRestartKeepsBindingExclusive() throws {
        let (model, root, rt, old, _) = try makeAccountFixture(legacy: true)
        defer { dispose(model, root) }
        rt.vmState = .running
        rt.bootedMode = .hostDirect
        try rt.authorizeDesktop(XCTUnwrap(rt.desktopApps.presentation.grant))
        let owner = try XCTUnwrap(rt.beginOperation(.bind))
        rt.teardown(error: nil)
        XCTAssertNotNil(rt.deferredDesktopGrant)
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        var started = false
        rt.hostMemoryPressure = { .normal }
        rt.onStartVMForTesting = { _, purpose, done in
            started = true
            XCTAssertEqual(purpose, .desktopApp)
            XCTAssertEqual(rt.operation, owner)
            XCTAssertNil(model.store.reserve(.reset, for: rt.id))
            XCTAssertFalse(model.store.transactionPending(rt.id))
            XCTAssertEqual(rt.desktopApps.presentation.installed, old.apps.first)
            done?(.success(()))
            return true
        }
        rt.finishFixedNodeBinding(secret: secret, node: try NodeURI.parse(secret.exit).get(), probe: nil,
                                  permit: owner, restarted: nil) { done in
            rt.start(owner: owner, completion: done)
        }
        XCTAssertTrue(started)
        XCTAssertNil(rt.operation)
        XCTAssertNil(rt.deferredDesktopGrant)
        XCTAssertEqual(try model.store.load(rt.id).network, .fixedNode)
        XCTAssertTrue(model.store.isFixedNodeLocked(rt.id))
    }

    func testDeferredGrantBindingRejectsStalePermitPendingJournalAndQuit() throws {
        let (model, root, rt, _, bytes) = try makeAccountFixture(network: .fixedNode, legacy: true)
        defer { dispose(model, root) }
        let store = model.store, id = rt.id
        let grant = try XCTUnwrap(rt.desktopApps.presentation.grant)
        let stale = try XCTUnwrap(store.reserve(.bind, for: id))
        store.release(stale)
        let binding = try XCTUnwrap(store.reserve(.bind, for: id))
        XCTAssertThrowsError(try store.authorizeDesktopAfterBinding(grant, binding: stale))
        let txn = store.transactionDirectory(id)
        try FileManager.default.createDirectory(at: txn, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try store.authorizeDesktopAfterBinding(grant, binding: binding))
        try FileManager.default.removeItem(at: txn)
        XCTAssertEqual(store.state(of: id), .operating(binding))
        store.diskCheckpoint = { [weak store] point in
            guard point == "desktop.beforeRename", let store else { return }
            guard case .operating(let permit) = store.state(of: id) else { return XCTFail("lost exclusion") }
            XCTAssertEqual(permit.kind, .desktopApps)
            XCTAssertNil(store.reserve(.reset, for: id))
            store.closeAccountWrites()
        }
        XCTAssertThrowsError(try store.authorizeDesktopAfterBinding(grant, binding: binding))
        XCTAssertFalse(store.accountWritesOpen)
        XCTAssertFalse(store.withAccountLock { store.leases.hasOwner(id) })
        XCTAssertEqual(try Data(contentsOf: rt.paths.accountDesktopAppsFile(id)), bytes)
    }

    func testDeferredGrantRestartFailureRemainsVisibleAndDoesNotBlockBoot() throws {
        let (model, root, rt, _, bytes) = try makeAccountFixture(legacy: true)
        defer { dispose(model, root) }
        rt.vmState = .running
        try rt.authorizeDesktop(XCTUnwrap(rt.desktopApps.presentation.grant))
        try Data("replacement".utf8).write(to: rt.paths.disk(rt.id), options: .atomic)
        rt.onStopForTesting = { $0() }
        rt.hostMemoryPressure = { .normal }
        var boot: VMBootPurpose?
        rt.onStartVMForTesting = { _, purpose, _ in boot = purpose; return true }
        XCTAssertTrue(rt.runStoppedOperation(.restart, onFailure: { _ in XCTFail() }) { _ in rt.start() })
        XCTAssertEqual(boot, .standard)
        XCTAssertEqual(rt.workspaceBannerError, DesktopAppUX.grantFailure)
        XCTAssertNil(rt.deferredDesktopGrant)
        XCTAssertEqual(try Data(contentsOf: rt.paths.accountDesktopAppsFile(rt.id)), bytes)
    }

    func testDeferredGrantDuringStartYieldCompletesOnSuccessFailureOrCancellation() async throws {
        for outcome in ["success", "failure", "cancel"] {
            let (model, root, rt, old, _) = try makeAccountFixture(legacy: true)
            defer { dispose(model, root) }
            var yielding = true
            rt.needsYieldBeforeStartVM = { yielding }
            rt.yieldBeforeStartVM = { yielding = false; return outcome == "success" }
            var boots = [VMBootPurpose]()
            rt.hostMemoryPressure = { .normal }
            rt.onStartVMForTesting = { _, purpose, completion in
                boots.append(purpose)
                completion?(.success(()))
                return true
            }
            let done = expectation(description: outcome)
            rt.start { _ in done.fulfill() }
            XCTAssertEqual(rt.vmState, .starting)
            try rt.authorizeDesktop(XCTUnwrap(rt.desktopApps.presentation.grant))
            if outcome == "cancel" { XCTAssertTrue(rt.stop()) }
            await fulfillment(of: [done], timeout: 5)
            XCTAssertNil(rt.deferredDesktopGrant, outcome)
            XCTAssertEqual(rt.desktopApps.presentation.installed, old.apps.first, outcome)
            XCTAssertEqual(boots, outcome == "success" ? [.desktopApp] : [], outcome)
            XCTAssertNil(rt.operation)
        }
    }

    func testStoppedStartConsumesPreviouslyConfirmedGrantWithoutAnotherPrompt() throws {
        let (model, root, rt, _, _) = try makeAccountFixture(legacy: true)
        defer { dispose(model, root) }
        rt.vmState = .starting
        try rt.authorizeDesktop(XCTUnwrap(rt.desktopApps.presentation.grant))
        rt.vmState = .stopped
        rt.hostMemoryPressure = { .normal }
        var boot: VMBootPurpose?
        rt.onStartVMForTesting = { _, purpose, _ in boot = purpose; return true }
        model.powerToggle(rt)
        XCTAssertNil(model.dialog)
        XCTAssertNil(rt.deferredDesktopGrant)
        XCTAssertEqual(boot, .desktopApp)
        rt.teardown(error: nil)
        XCTAssertNil(rt.lastError)
    }

    func testLegacyDeferredGrantRejectsChangedGenerationPendingJobAndQuit() throws {
        for change in ["generation", "pending", "quit", "replacement", "attribute"] {
            let (model, root, rt, old, _) = try makeAccountFixture(legacy: true)
            defer { dispose(model, root) }
            let file = rt.paths.accountDesktopAppsFile(rt.id)
            let grant = try XCTUnwrap(rt.desktopApps.presentation.grant)
            rt.vmState = .running
            try rt.authorizeDesktop(grant)
            switch change {
            case "generation":
                try DesktopAppRegistration(disk: old.disk, neverAdmitted: false, accountInstance: old.accountInstance)
                    .writeRenumberedLegacy(to: file)
            case "pending":
                var pending = old
                pending.pending = .init(jobID: DesktopGuest.newID(), kind: .upgrade)
                try pending.writeRenumberedLegacy(to: file)
            case "replacement": try Data("changed".utf8).write(to: rt.paths.disk(rt.id), options: .atomic)
            case "attribute": XCTAssertEqual(setxattr(file.path, "com.cchouse.disk-volume-uuid", "bad", 3, 0, 0), 0)
            default: rt.closeAdmission()
            }
            let before = try Data(contentsOf: file)
            rt.teardown(error: nil)
            XCTAssertNil(rt.deferredDesktopGrant)
            XCTAssertEqual(try Data(contentsOf: file), before, change)
            if change == "pending" || change == "replacement" || change == "attribute" {
                XCTAssertNil(rt.desktopApps.presentation.grant)
            }
        }
    }

    func testLegacyGrantRejectsBusyAccountAndRechecksImmediatelyBeforeRename() throws {
        let (model, root, rt, _, bytes) = try makeAccountFixture(legacy: true)
        defer { dispose(model, root) }
        let grant = try XCTUnwrap(rt.desktopApps.presentation.grant)
        let owner = try XCTUnwrap(model.store.reserve(.reset, for: rt.id))
        XCTAssertThrowsError(try rt.authorizeDesktop(grant))
        model.store.release(owner)
        let txn = model.store.transactionDirectory(rt.id)
        model.store.diskCheckpoint = { step in
            if step == "desktop.beforeRename" {
                try? FileManager.default.createDirectory(at: txn, withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])
            }
        }
        XCTAssertThrowsError(try rt.authorizeDesktop(grant))
        XCTAssertTrue(model.store.transactionPending(rt.id))
        XCTAssertEqual(try Data(contentsOf: rt.paths.accountDesktopAppsFile(rt.id)), bytes)
        XCTAssertNil(rt.operation)
        try FileManager.default.removeItem(at: txn)
        model.store.diskCheckpoint = { _ in }
        try rt.authorizeDesktop(grant)
        XCTAssertFalse(rt.desktopApps.presentation.diskMismatch)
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
        XCTAssertTrue(scopeNote.contains("Claude Code 和浏览器资料"))
        XCTAssertFalse(scopeNote.contains("保留登录状态"))
        XCTAssertTrue(scopeNote.contains("配置"))
        XCTAssertTrue(scopeNote.contains("桌面应用"))
        XCTAssertTrue(scopeNote.contains("不包含"))

        XCTAssertEqual(stoppedRow.spec.remedy, .exportBackup)
        XCTAssertNil(DesktopAppUX.exportRefusal(
            runningVM: false, installed: false, active: false, canExit: false,
            hasControl: false, stopUnverified: false, diskMismatch: true
        ))

        // Export sheet scope note explicitly states coverage for both normal and fixed-node accounts.
        let plainExportNote = ExportSheetSpec.derive(phase: .form, mode: .offline, needsBinding: false,
                                                     lifecycleRefusal: nil, stopping: false).nodeNote ?? ExportSheetSpec.standardNote
        XCTAssertTrue(plainExportNote.contains("Claude Code 和浏览器资料"))
        XCTAssertTrue(plainExportNote.contains("配置"))
        XCTAssertTrue(plainExportNote.contains("桌面应用"))
        XCTAssertTrue(plainExportNote.contains("不包含"))
        let fixedExportNote = try XCTUnwrap(ExportSheetSpec.derive(phase: .form, mode: .fixedNode, needsBinding: false,
                                                                  lifecycleRefusal: nil, stopping: false).nodeNote)
        XCTAssertTrue(fixedExportNote.contains("含加密的网络凭据"))
        XCTAssertTrue(fixedExportNote.contains("Claude Code 和浏览器资料"))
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
            authorizedDesktopDisk: nil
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

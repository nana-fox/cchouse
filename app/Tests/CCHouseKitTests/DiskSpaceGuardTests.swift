import AppKit
import CCHCore
import Darwin
import Foundation
import os
import XCTest
@testable import CCHouseKit

@MainActor
final class DiskSpaceGuardTests: XCTestCase {

    // MARK: - Module 1: 24 GiB Sparse Fresh Clone Disk

    private static let supportedGen1Version = "13.20261215.1"
    private static let supportedGen2Version = "13.20261221.1"
    private static let unsupportedOldVersion = "13.20261204.1"
    private static let twelveGiB: UInt64 = LocalProvisioner.targetDiskSize
    private static let twentyFourGiB: UInt64 = 24 << 30

    private static var cachedSparse12GiBSHA256: String?

    private func makeTempRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-disk-guard-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func cleanupRoot(_ root: URL) {
        let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        while let child = entries?.nextObject() as? URL {
            if (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                _ = chmod(child.path, 0o700)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func fileSize(_ url: URL) throws -> UInt64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return UInt64(st.st_size)
    }

    private func allocatedBytes(_ url: URL) throws -> UInt64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return UInt64(st.st_blocks) * 512
    }

    private func writeSparseFile(at url: URL, size: UInt64) throws {
        let fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard ftruncate(fd, off_t(size)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Installs a verified local base template with either a 12 GiB sparse disk or a small disk.
    private func installBase(in paths: CCHPaths, version: String, size: UInt64) throws -> BaseManifest {
        let diskURL = paths.baseDisk
        let efiURL = paths.baseEFI
        try writeSparseFile(at: diskURL, size: size)
        try Data("efi-template".utf8).write(to: efiURL)

        let diskSHA: String
        if size == Self.twelveGiB, let cached = Self.cachedSparse12GiBSHA256 {
            diskSHA = cached
        } else {
            diskSHA = try ProvisioningMedia.sha256(diskURL)
            if size == Self.twelveGiB {
                Self.cachedSparse12GiBSHA256 = diskSHA
            }
        }
        let efiSHA = try ProvisioningMedia.sha256(efiURL)
        let diskID = version == Self.supportedGen2Version
            ? "05a029e7e12c55b6b8fb55da68fdd43c817ac1b857d1f4e4af3a8759ea4dfcb2"
            : "b888483b5cc4f9892a2f882e149191e74cc921a5b9e9d21a4929c1ce2495106f"
        let manifest = BaseManifest(version: version, diskID: diskID,
                                    diskSHA256: diskSHA, diskSize: size, efiSHA256: efiSHA)
        try FileOps.writeAtomically(try manifest.encoded(), to: paths.baseManifest, mode: 0o644)
        return manifest
    }

    func testSupportedTwoGen12GiBTemplatesExpandFreshCreateAndResetTo24GiBSparse() throws {
        for version in [Self.supportedGen1Version, Self.supportedGen2Version] {
            let root = try makeTempRoot("expand-\(version)")
            defer { cleanupRoot(root) }
            let paths = CCHPaths(root: root)
            let store = AccountStore(paths: paths, secrets: MemorySecretStore())
            try store.prepareDirectories()
            let base = try installBase(in: paths, version: version, size: Self.twelveGiB)

            XCTAssertTrue(AccountStore.shouldExpandFreshClone(base))

            let id = try XCTUnwrap(AccountID("env1"))
            let created = try store.create(id: id, displayName: "Env 1", network: .offline,
                                           node: nil, secret: nil, probe: nil)
            XCTAssertEqual(created.baseVersion, version)
            XCTAssertEqual(try fileSize(paths.disk(id)), Self.twentyFourGiB)
            XCTAssertLessThan(try allocatedBytes(paths.disk(id)), 64 << 20)
            // Original base template must stay 12 GiB untouched.
            XCTAssertEqual(try fileSize(paths.baseDisk), Self.twelveGiB)
            // Fresh registration must match the expanded disk identity.
            let regAfterCreate = DesktopAppRegistration.inspect(in: paths.accountDir(id), disk: paths.disk(id), root: root)
            guard case .matched = regAfterCreate else {
                return XCTFail("Expected matched registration after create for \(version), got \(regAfterCreate)")
            }

            // Reset must also produce a 24 GiB sparse clone with refreshed identity while keeping base at 12 GiB.
            let originalIdentity = try DesktopDiskIdentity(disk: paths.disk(id))
            _ = try store.reset(id)
            XCTAssertEqual(try fileSize(paths.disk(id)), Self.twentyFourGiB)
            XCTAssertLessThan(try allocatedBytes(paths.disk(id)), 64 << 20)
            XCTAssertEqual(try fileSize(paths.baseDisk), Self.twelveGiB)
            let resetIdentity = try DesktopDiskIdentity(disk: paths.disk(id))
            XCTAssertNotEqual(resetIdentity, originalIdentity)
            let regAfterReset = DesktopAppRegistration.inspect(in: paths.accountDir(id), disk: paths.disk(id), root: root)
            guard case .matched = regAfterReset else {
                return XCTFail("Expected matched registration after reset for \(version), got \(regAfterReset)")
            }
        }
    }

    func testVersionAloneDoesNotAuthorizeExpansion() {
        let hash = String(repeating: "f", count: 64)
        let other = BaseManifest(version: Self.supportedGen2Version, diskID: hash, diskSHA256: hash,
                                 diskSize: Self.twelveGiB, efiSHA256: hash)
        XCTAssertFalse(AccountStore.shouldExpandFreshClone(other))
    }

    func testSmallDiskAndUnsupportedOldTemplateDoNotExpand() throws {
        // 1. Small disk with supported version -> never guessed expandable.
        do {
            let root = try makeTempRoot("small-disk")
            defer { cleanupRoot(root) }
            let paths = CCHPaths(root: root)
            let store = AccountStore(paths: paths, secrets: MemorySecretStore())
            try store.prepareDirectories()
            let smallSize: UInt64 = 64 * 1024
            let base = try installBase(in: paths, version: Self.supportedGen2Version, size: smallSize)

            XCTAssertFalse(AccountStore.shouldExpandFreshClone(base))
            let id = try XCTUnwrap(AccountID("small1"))
            _ = try store.create(id: id, displayName: "Small", network: .offline, node: nil, secret: nil, probe: nil)
            XCTAssertEqual(try fileSize(paths.disk(id)), smallSize)
            _ = try store.reset(id)
            XCTAssertEqual(try fileSize(paths.disk(id)), smallSize)
        }

        // 2. Unknown/old template version even if 12 GiB -> never guessed expandable.
        do {
            let root = try makeTempRoot("old-template")
            defer { cleanupRoot(root) }
            let paths = CCHPaths(root: root)
            let store = AccountStore(paths: paths, secrets: MemorySecretStore())
            try store.prepareDirectories()
            let base = try installBase(in: paths, version: Self.unsupportedOldVersion, size: Self.twelveGiB)

            XCTAssertFalse(AccountStore.shouldExpandFreshClone(base))
            let id = try XCTUnwrap(AccountID("old1"))
            _ = try store.create(id: id, displayName: "Old", network: .offline, node: nil, secret: nil, probe: nil)
            XCTAssertEqual(try fileSize(paths.disk(id)), Self.twelveGiB)
            _ = try store.reset(id)
            XCTAssertEqual(try fileSize(paths.disk(id)), Self.twelveGiB)
        }
    }

    func testExpandFailureRollsBackCreateAndResetAndRecoveryPreservesCommitBoundary() throws {
        let root = try makeTempRoot("fault-inject")
        defer { cleanupRoot(root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        _ = try installBase(in: paths, version: Self.supportedGen2Version, size: Self.twelveGiB)

        // 1. Fault during create expand -> rollback, no published account, base stays 12 GiB.
        store.expandCloneDisk = { _, _ in
            errno = EIO
            return -1
        }
        let failID = try XCTUnwrap(AccountID("failcreate"))
        XCTAssertThrowsError(try store.create(id: failID, displayName: "Fail", network: .offline,
                                              node: nil, secret: nil, probe: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.accountDir(failID).path))
        XCTAssertFalse(store.transactionPending(failID))
        XCTAssertEqual(try fileSize(paths.baseDisk), Self.twelveGiB)

        // 2. Create an existing account with an existing 12 GiB disk (simulating pre-existing environment).
        store.expandCloneDisk = { fd, size in ftruncate(fd, off_t(size)) }
        let existingID = try XCTUnwrap(AccountID("existing1"))
        _ = try store.create(id: existingID, displayName: "Existing", network: .offline,
                             node: nil, secret: nil, probe: nil)
        // Replace with a 12 GiB disk to represent an existing 12 GiB account before reset.
        try writeSparseFile(at: paths.disk(existingID), size: Self.twelveGiB)
        let originalIdentity = try DesktopDiskIdentity(disk: paths.disk(existingID))

        // 3. Fault during reset expand (before commit) -> original 12 GiB disk & identity untouched.
        store.expandCloneDisk = { _, _ in
            errno = ENOSPC
            return -1
        }
        XCTAssertThrowsError(try store.reset(existingID))
        let preCommitRecovery = store.recoverInterruptedTransactions()
        XCTAssertTrue(preCommitRecovery.resetFailed.isEmpty)
        XCTAssertEqual(try fileSize(paths.disk(existingID)), Self.twelveGiB)
        XCTAssertEqual(try DesktopDiskIdentity(disk: paths.disk(existingID)), originalIdentity)
        XCTAssertEqual(try fileSize(paths.baseDisk), Self.twelveGiB)

        // 4. Crash after commit (.afterConfig) during reset -> recovery finishes with 24 GiB disk + matched identity.
        store.expandCloneDisk = { fd, size in ftruncate(fd, off_t(size)) }
        struct SimulatedCrash: Error {}
        XCTAssertThrowsError(try store.reset(existingID) { checkpoint in
            if checkpoint == .afterConfig { throw SimulatedCrash() }
        })
        XCTAssertTrue(store.transactionPending(existingID))

        let postCommitRecovery = store.recoverInterruptedTransactions()
        XCTAssertEqual(postCommitRecovery.resetRecovered, [existingID])
        XCTAssertEqual(try fileSize(paths.disk(existingID)), Self.twentyFourGiB)
        XCTAssertNotEqual(try DesktopDiskIdentity(disk: paths.disk(existingID)), originalIdentity)
        XCTAssertEqual(try fileSize(paths.baseDisk), Self.twelveGiB)
        let regAfterRecovery = DesktopAppRegistration.inspect(in: paths.accountDir(existingID),
                                                              disk: paths.disk(existingID), root: root)
        guard case .matched = regAfterRecovery else {
            return XCTFail("Expected matched registration after reset recovery, got \(regAfterRecovery)")
        }
    }

    // MARK: - Module 2: Desktop 2 GiB Headroom + Cross-Account Install Serialization

    func testDesktopHostHeadroomAddedOnceAndGuardsOverflow() throws {
        XCTAssertEqual(DesktopSpaceBudget.hostHeadroomBytes, 2 << 30)

        let base: UInt64 = 1_500_000_000
        let required = try DesktopArtifactStore.hostRequiredBytes(base, target: .accountDisk)
        XCTAssertEqual(required, base + DesktopSpaceBudget.hostHeadroomBytes)

        // Overflow must fail with checkFailed instead of trapping.
        let nearMax = UInt64.max - (1 << 30)
        XCTAssertThrowsError(try DesktopArtifactStore.hostRequiredBytes(nearMax, target: .cache)) { error in
            XCTAssertEqual(error as? DesktopSpaceFailure, .checkFailed(target: .host(.cache, requiredBytes: nearMax)))
        }
    }

    func testDesktopRecheckCapacityDoesNotDoubleCountHeadroom() async throws {
        let root = try makeTempRoot("recheck-once")
        defer { cleanupRoot(root) }
        let paths = CCHPaths(root: root)
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }

        let id = try XCTUnwrap(AccountID("recheck1"))
        let config = AccountConfig(id: id, displayName: "Recheck", macAddress: "02:00:00:00:00:71",
                                   cpus: 2, memoryMiB: 4096, network: .offline, proxy: nil, machineIdB64: "")
        _ = try model.store.save(config)
        let rt = model.added(config)
        try writeSparseFile(at: paths.disk(id), size: 4096)

        let observedRequired = OSAllocatedUnfairLock(initialState: [UInt64]())
        model.store.desktopCatalog.artifacts.hostSpaceOverride = { _, bytes in
            observedRequired.withLock { $0.append(bytes) }
        }
        let expected = DesktopSpaceBudget.minimumBytes + DesktopSpaceBudget.hostHeadroomBytes
        try await rt.desktopApps.recheckCapacity(.macSpace(requiredBytes: expected, target: .accountDisk))
        XCTAssertEqual(observedRequired.withLock { $0 }, [expected])
    }

    // MARK: - Module 3: Host Disk Space Guard (5/6 GiB Hysteresis, 2 GiB Critical, Low-Space Start)

    func testHostDiskSpaceHysteresisAndGiBFormatting() {
        var guardState = HostDiskSpaceGuard()
        let fiveGiB = HostDiskSpaceGuard.warningEnterBytes
        let sixGiB = HostDiskSpaceGuard.warningExitBytes
        let twoGiB = HostDiskSpaceGuard.criticalBytes

        XCTAssertEqual(fiveGiB, 5 << 30)
        XCTAssertEqual(sixGiB, 6 << 30)
        XCTAssertEqual(twoGiB, 2 << 30)
        XCTAssertEqual(HostDiskSpaceGuard.formatGiB(fiveGiB), "5.0 GiB")
        XCTAssertEqual(HostDiskSpaceGuard.formatGiB(twoGiB), "2.0 GiB")

        // Exactly 5 GiB stays normal.
        XCTAssertEqual(guardState.update(availableBytes: fiveGiB), .normal)
        // 5 GiB - 1 enters low warning.
        XCTAssertEqual(guardState.update(availableBytes: fiveGiB - 1), .low(availableBytes: fiveGiB - 1))
        // 5.5 GiB stays low (hysteresis).
        let fiveHalf = fiveGiB + (512 << 20)
        XCTAssertEqual(guardState.update(availableBytes: fiveHalf), .low(availableBytes: fiveHalf))
        // 6 GiB - 1 still stays low.
        XCTAssertEqual(guardState.update(availableBytes: sixGiB - 1), .low(availableBytes: sixGiB - 1))
        // 6 GiB clears warning.
        XCTAssertEqual(guardState.update(availableBytes: sixGiB), .normal)

        // Critical (< 2 GiB) -> recovers to low at 3 GiB -> clears at 6 GiB.
        XCTAssertEqual(guardState.update(availableBytes: twoGiB), .low(availableBytes: twoGiB))
        XCTAssertEqual(guardState.update(availableBytes: twoGiB - 1), .critical(availableBytes: twoGiB - 1))
        XCTAssertEqual(guardState.update(availableBytes: 3 << 30), .low(availableBytes: 3 << 30))
        XCTAssertEqual(guardState.update(availableBytes: sixGiB), .normal)
    }

    func testLowSpaceDefersBackgroundProvisioningAndCriticalBlocksCreateResetButAllowsConfirmedStart() async throws {
        let root = try makeTempRoot("appmodel-space")
        defer { cleanupRoot(root) }
        let paths = CCHPaths(root: root)
        let freeBytes = OSAllocatedUnfairLock(initialState: UInt64(10 << 30))

        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }
        model.store.availableBytes = { _ in freeBytes.withLock { $0 } }

        let id = try XCTUnwrap(AccountID("spaceenv"))
        let config = AccountConfig(id: id, displayName: "Space Env", macAddress: "02:00:00:00:00:72",
                                   cpus: 2, memoryMiB: 4096, network: .offline, proxy: nil, machineIdB64: "")
        _ = try model.store.save(config)
        let rt = model.added(config)
        model.selectedID = id

        // Normal (10 GiB): background provisioning allowed, no warning.
        XCTAssertEqual(model.refreshHostDiskSpace(), .normal)
        XCTAssertNil(model.hostDiskSpaceWarning)
        XCTAssertTrue(model.canProvisionBaseInBackground)

        // Drop to 4.5 GiB: warning banner active, background provisioning deferred.
        freeBytes.withLock { $0 = (4 << 30) + (512 << 20) }
        XCTAssertEqual(model.refreshHostDiskSpace(), .low(availableBytes: (4 << 30) + (512 << 20)))
        XCTAssertNotNil(model.hostDiskSpaceWarning)
        XCTAssertFalse(model.canProvisionBaseInBackground)

        // Rise to 5.5 GiB: hysteresis keeps warning & keeps background provisioning deferred.
        freeBytes.withLock { $0 = (5 << 30) + (512 << 20) }
        XCTAssertEqual(model.refreshHostDiskSpace(), .low(availableBytes: (5 << 30) + (512 << 20)))
        XCTAssertFalse(model.canProvisionBaseInBackground)

        // Drop to 1.5 GiB (critical): create & reset are deferred with explicit dialog; active power-on prompts risk.
        freeBytes.withLock { $0 = (1 << 30) + (512 << 20) }
        XCTAssertEqual(model.refreshHostDiskSpace(), .critical(availableBytes: (1 << 30) + (512 << 20)))

        XCTAssertThrowsError(try model.store.create(id: AccountID("new")!, displayName: "New", network: .offline,
                                                     node: nil, secret: nil, probe: nil)) {
            XCTAssertEqual(UserErrorFormatter.message($0), HostDiskSpaceGuard.cloneRefusal)
        }
        XCTAssertThrowsError(try model.store.reset(id)) {
            XCTAssertEqual(UserErrorFormatter.message($0), HostDiskSpaceGuard.cloneRefusal)
        }
        // Reset blocked below 2 GiB (never runs reset).
        model.dialog = .reset(rt)
        model.reset(rt)
        model.dialog = nil
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        guard case .error(let resetMsg)? = model.dialog else {
            return XCTFail("Expected low-space error dialog for reset, got \(String(describing: model.dialog))")
        }
        XCTAssertTrue(resetMsg.contains("GiB"))
        model.dialog = nil

        // User-initiated powerToggle below 2 GiB shows risk confirmation dialog, allowing continue.
        rt.hostMemoryPressure = { .normal }
        var startAttempts = 0
        rt.onStartVMForTesting = { _, _, completion in
            startAttempts += 1
            completion?(.success(()))
            return true
        }
        var refusal: String?
        rt.start { if case .failure(let error) = $0 { refusal = UserErrorFormatter.message(error) } }
        XCTAssertEqual(refusal, HostDiskSpaceGuard.startRefusal)
        model.powerToggle(rt)
        guard case .lowDiskSpaceStart(let promptRT, let avail, let announce)? = model.dialog else {
            return XCTFail("Expected .lowDiskSpaceStart dialog, got \(String(describing: model.dialog))")
        }
        XCTAssertTrue(promptRT === rt)
        XCTAssertEqual(avail, (1 << 30) + (512 << 20))
        XCTAssertEqual(startAttempts, 0)

        // Confirming continues directly without recursive re-prompting.
        model.dialog = nil
        model.confirmLowDiskSpaceStart(rt, action: announce)
        XCTAssertNil(model.dialog)
        XCTAssertEqual(startAttempts, 1)

        rt.vmState = .running
        model.handleSystemWake()
        XCTAssertEqual(rt.vmState, .running)
        rt.vmState = .stopped
        // Recover to 6 GiB: warning clears and background provisioning allowed again.
        freeBytes.withLock { $0 = 6 << 30 }
        XCTAssertEqual(model.refreshHostDiskSpace(), .normal)
        XCTAssertNil(model.hostDiskSpaceWarning)
        XCTAssertTrue(model.canProvisionBaseInBackground)
    }
}

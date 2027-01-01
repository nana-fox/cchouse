import AppKit
import CCHCore
import CryptoKit
import Darwin
import Foundation
import os
import Virtualization
import XCTest
@testable import CCHouseKit

@MainActor
final class DesktopSpaceFailureTests: XCTestCase {
    private static let baseDiskID = String(repeating: "a", count: 64)
    private static let manifestDigest = "fd2ee2569423d316e913871ad7b1d56e0a6914813d9196d0209332ef43c99c81"
    private static let packageDigest = "97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"
    private static let manifestData = Data(#"{"version":1,"app_id":"claude-desktop","app_version":"1:2.0~rc1-1","base_disk_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","architecture":"arm64","packages":[{"name":"claude-desktop","version":"1:2.0~rc1-1","architecture":"arm64","size":9,"sha256":"97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"}],"base_packages":[],"ext4_peak_bytes":1073741824,"ext4_peak_inodes":4096,"apfs_growth_bytes":1200000000,"keyring_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}"#.utf8)
    private static let artifactData = Data("test deb\n".utf8)
    private static let packageURL = "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/example.deb"

    private func eventually(timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }

    func testMacSpaceFailureAndGuidance() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-space-mac-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let required = UInt64.max
        XCTAssertThrowsError(try DesktopArtifactStore.requireDiskSpace(root, bytes: required, target: .cache)) { error in
            XCTAssertEqual(error as? DesktopSpaceFailure, .macSpace(requiredBytes: required, target: .cache))
        }

        let firstInstall = DesktopAppRowSpec.derive(.init(failure: .space(.mac(requiredBytes: 2_100_000_000))))
        XCTAssertTrue(firstInstall.red)
        XCTAssertEqual(firstInstall.open, .disabled)
        XCTAssertEqual(firstInstall.exit, .hidden)
        XCTAssertNil(firstInstall.remedy)
        XCTAssertEqual(firstInstall.text, "Mac 空间不足（需 2.1 GB）")
        let note = try XCTUnwrap(firstInstall.note)
        XCTAssertTrue(note.contains("Mac"))
        XCTAssertTrue(note.contains("清理"))

        let upgradeRunning = DesktopAppRowSpec.derive(.init(
            installed: true, knownActive: true, canExit: true,
            failure: .space(.mac(requiredBytes: 3_200_000_000)), update: true
        ))
        XCTAssertTrue(upgradeRunning.red)
        XCTAssertEqual(upgradeRunning.open, .current)
        XCTAssertEqual(upgradeRunning.exit, .available)
        XCTAssertEqual(upgradeRunning.text, "Mac 空间不足（需 3.2 GB）")
        XCTAssertEqual(upgradeRunning.note, note)

        let actionMsg = DesktopAppUX.actionError(DesktopSpaceFailure.macSpace(requiredBytes: 2_100_000_000, target: .cache))
        XCTAssertTrue(actionMsg.contains("Mac 空间不足"))
        XCTAssertTrue(actionMsg.contains("2.1 GB"))
        XCTAssertTrue(actionMsg.contains("Mac"))
    }

    func testAccountSpaceShortfallsDistinguishBytesInodesAndBoth() throws {
        let bytesSpec = DesktopAppRowSpec.derive(.init(failure: .space(.accountBytes(requiredBytes: 2_100_000_000))))
        XCTAssertTrue(bytesSpec.red)
        XCTAssertEqual(bytesSpec.open, .disabled)
        XCTAssertEqual(bytesSpec.text, "环境内空间不足（需 2.1 GB）")
        let bytesNote = try XCTUnwrap(bytesSpec.note)
        XCTAssertTrue(bytesNote.contains("此环境"))
        XCTAssertTrue(bytesNote.contains("终端"))

        let inodesSpec = DesktopAppRowSpec.derive(.init(failure: .space(.accountInodes(requiredInodes: 5_120))))
        XCTAssertTrue(inodesSpec.red)
        XCTAssertEqual(inodesSpec.open, .disabled)
        XCTAssertEqual(inodesSpec.text, "环境内可用文件数不足（需 5120 个）")
        let inodesNote = try XCTUnwrap(inodesSpec.note)
        XCTAssertTrue(inodesNote.contains("此环境"))
        XCTAssertTrue(inodesNote.contains("小文件"))

        let bothSpec = DesktopAppRowSpec.derive(.init(
            installed: true, knownActive: true, canExit: true,
            failure: .space(.accountBytesAndInodes(requiredBytes: 3_200_000_000, requiredInodes: 8_192)),
            update: true
        ))
        XCTAssertTrue(bothSpec.red)
        XCTAssertEqual(bothSpec.open, .current)
        XCTAssertEqual(bothSpec.exit, .available)
        XCTAssertEqual(bothSpec.text, "环境内空间不足（需 3.2 GB，8192 个可用文件数）")
        XCTAssertNotNil(bothSpec.note)

        let actionBytes = DesktopAppUX.actionError(
            DesktopSpaceFailure.accountSpace(requiredBytes: 2_100_000_000, requiredInodes: 5_120, shortfall: .bytes)
        )
        XCTAssertTrue(actionBytes.contains("环境内空间不足"))
        XCTAssertTrue(actionBytes.contains("2.1 GB"))

        let actionInodes = DesktopAppUX.actionError(
            DesktopSpaceFailure.accountSpace(requiredBytes: 2_100_000_000, requiredInodes: 5_120, shortfall: .inodes)
        )
        XCTAssertTrue(actionInodes.contains("环境内可用文件数不足"))
        XCTAssertTrue(actionInodes.contains("5120"))
    }

    func testSpaceCheckFailureDistinguishedFromInsufficientSpace() async throws {
        // 1. Missing disk path -> host checkFailed (never misreported as macSpace).
        let missing = URL(fileURLWithPath: "/tmp/cch-nonexistent-disk-\(UUID().uuidString).raw")
        XCTAssertThrowsError(try DesktopArtifactStore.requireDiskSpace(missing, bytes: 1_024, target: .accountDisk)) { error in
            XCTAssertEqual(
                error as? DesktopSpaceFailure,
                .checkFailed(target: .host(.accountDisk, requiredBytes: 1_024))
            )
        }

        // 2. Non-APFS and arithmetic overflow -> host checkFailed.
        XCTAssertThrowsError(try DesktopArtifactStore.evaluateHostSpace(
            fsType: "exfat", availableBytes: 100_000_000_000, requiredBytes: 1_024, target: .cache
        )) { error in
            XCTAssertEqual(error as? DesktopSpaceFailure, .checkFailed(target: .host(.cache, requiredBytes: 1_024)))
        }
        XCTAssertThrowsError(try DesktopArtifactStore.evaluateHostSpace(
            fsType: "apfs", availableBytes: nil, requiredBytes: 1_024, target: .accountDisk
        )) { error in
            XCTAssertEqual(error as? DesktopSpaceFailure, .checkFailed(target: .host(.accountDisk, requiredBytes: 1_024)))
        }

        // 3. Row copy & guidance for Mac check failure vs Account check failure.
        let macCheck = DesktopAppRowSpec.derive(.init(failure: .space(.checkFailed(.mac))))
        XCTAssertTrue(macCheck.red)
        XCTAssertEqual(macCheck.open, .disabled)
        XCTAssertEqual(macCheck.text, "空间检测失败")
        XCTAssertTrue(try XCTUnwrap(macCheck.note).contains("Mac"))

        let accountCheck = DesktopAppRowSpec.derive(.init(installed: true, failure: .space(.checkFailed(.account))))
        XCTAssertTrue(accountCheck.red)
        XCTAssertEqual(accountCheck.open, .current)
        XCTAssertEqual(accountCheck.text, "空间检测失败")
        XCTAssertTrue(try XCTUnwrap(accountCheck.note).contains("环境"))

        // 4. Guest check failure on unexpected exit code, thrown error, and CancellationError propagation.
        let harness = try InstallHarness()
        defer { harness.close() }

        harness.rt.desktopApps.guestSpaceExec = { _, _, _ in 2 }
        do {
            try await harness.rt.desktopApps.recheckCapacity(.accountSpace(
                requiredBytes: 1_500_000_000, requiredInodes: 5_120, shortfall: .bytes
            ))
            XCTFail("Expected checkFailed on exit 2")
        } catch let failure as DesktopSpaceFailure {
            XCTAssertEqual(failure, .checkFailed(target: .account(requiredBytes: 1_500_000_000, requiredInodes: 5_120)))
        }

        harness.rt.desktopApps.guestSpaceExec = { _, _, _ in
            throw AccountBackupCoordinator.BackupError.guestFailed("timeout")
        }
        do {
            try await harness.rt.desktopApps.recheckCapacity(.checkFailed(
                target: .account(requiredBytes: 1_500_000_000, requiredInodes: 5_120)
            ))
            XCTFail("Expected checkFailed on exec error")
        } catch let failure as DesktopSpaceFailure {
            XCTAssertEqual(failure, .checkFailed(target: .account(requiredBytes: 1_500_000_000, requiredInodes: 5_120)))
        }

        harness.rt.desktopApps.guestSpaceExec = { _, _, _ in throw CancellationError() }
        do {
            try await harness.rt.desktopApps.recheckCapacity(.checkFailed(
                target: .account(requiredBytes: 1_500_000_000, requiredInodes: 5_120)
            ))
            XCTFail("CancellationError must propagate")
        } catch is CancellationError {}
    }

    func testGuestSpaceScriptExitCodesWithPython() throws {
        // Verify the embedded Python script branches cleanly for ok (0), low bytes (10),
        // low inodes (11), both low (12), and non-ext4 / statvfs failure (2).
        let cases: [(mount: String, frsize: Int, bavail: Int, favail: Int, reqBytes: Int, reqInodes: Int, expected: Int32)] = [
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 4096, 1_000_000, 20_000, 1_000_000, 5_120, 0),
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 4096, 100, 20_000, 1_000_000, 5_120, 10),
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 4096, 1_000_000, 100, 1_000_000, 5_120, 11),
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 4096, 100, 100, 1_000_000, 5_120, 12),
            ("28 0 254:1 / / rw - tmpfs none rw\n", 4096, 1_000_000, 20_000, 1_000_000, 5_120, 2),
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 0, 1_000_000, 20_000, 1_000_000, 5_120, 2)
        ]
        let gib = (1 << 30) / 4096
        let free: [(mount: String, frsize: Int, bavail: Int, expected: Int32)] = [
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 4096, 0, 20),
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 4096, gib * 8 / 10, 27),
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 4096, gib * 2, 40),
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 4096, gib * 5, 70),
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 4096, gib * 20, 100),
            ("28 0 254:1 / / rw - ext4 /dev/vda1 rw\n", 4096, gib * 500, 120),
            ("28 0 254:1 / / rw - tmpfs none rw\n", 4096, gib, 2),
        ]
        let script = AccountDesktopApps.guestSpaceCheckScript
        let wrapper = """
        import builtins, io, os, types, sys
        mount = sys.argv[1]
        frsize, bavail, favail = int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
        req_b, req_i = sys.argv[5], sys.argv[6]
        script = sys.argv[7]
        real_open = builtins.open
        def fake_open(path, *a, **kw):
            if path == '/proc/self/mountinfo':
                return io.StringIO(mount)
            return real_open(path, *a, **kw)
        builtins.open = fake_open
        os.statvfs = lambda _: types.SimpleNamespace(f_frsize=frsize, f_bavail=bavail, f_favail=favail)
        sys.argv = ['check', req_b, req_i]
        exec(compile(script, '<guest-space>', 'exec'), {'__name__': '__main__'})
        """
        for item in cases {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = [
                "-I", "-c", wrapper,
                item.mount, String(item.frsize), String(item.bavail), String(item.favail),
                String(item.reqBytes), String(item.reqInodes), script
            ]
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, item.expected, "mount=\(item.mount) frsize=\(item.frsize) bavail=\(item.bavail) favail=\(item.favail)")
        }
        for item in free {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = ["-I", "-c", wrapper, item.mount, String(item.frsize), String(item.bavail), "0", "free", "", script]
            try proc.run()
            proc.waitUntilExit()
            XCTAssertEqual(proc.terminationStatus, item.expected, "free bavail=\(item.bavail) mount=\(item.mount)")
        }
    }

    func testOverviewDropsDisconnectedAndStaleReadings() async throws {
        let h = try InstallHarness()
        defer { h.close() }
        let rt = h.rt
        h.model.store.availableBytes = { _ in 80 << 30 }
        h.model.refreshHostDiskSpace()
        rt.desktopApps.guestSpaceExec = { _, _, _ in 28 }
        await rt.refreshGuestSpace()
        XCTAssertTrue(try XCTUnwrap(h.model.spaceNote(for: rt)).contains("0.8 GiB"))
        rt.guest.dropConnection()
        XCTAssertEqual(h.model.spaceNote(for: rt), "环境内还剩：暂时无法获取\nMac 还剩：80.0 GiB\n稍后会自动再试。")
    }

    func testOverviewMacReadFailureAndRecovery() async throws {
        let h = try InstallHarness()
        defer { h.close() }
        h.rt.desktopApps.guestSpaceExec = { _, _, _ in 50 }
        await h.rt.refreshGuestSpace()
        h.model.store.availableBytes = { _ in nil }
        h.model.refreshHostDiskSpace()
        XCTAssertEqual(h.model.spaceNote(for: h.rt), "环境内还剩：3.0 GiB\nMac 还剩：暂时无法获取\n稍后会自动再试。")
        h.model.store.availableBytes = { _ in 80 << 30 }
        h.model.refreshHostDiskSpace()
        XCTAssertNil(h.model.spaceNote(for: h.rt))
    }

    func testOverviewUsesTheVolumeThatBlockedInstallation() async throws {
        let h = try InstallHarness()
        defer { h.close() }
        let model = h.model, rt = h.rt, key = ObjectIdentifier(h.rt)
        let paths = model.store.paths
        model.store.availableBytes = { url in
            if url == paths.root { return 3 << 30 }
            if url == paths.disk(rt.id) { return 4 << 30 }
            return 80 << 30
        }
        model.refreshHostDiskSpace()
        rt.desktopApps.guestSpaceExec = { _, _, _ in 100 }
        await rt.refreshGuestSpace()
        XCTAssertNil(model.spaceNote(for: rt))
        model.desktopCapacity[key] = .macSpace(requiredBytes: 6 << 30, target: .cache)
        XCTAssertTrue(try XCTUnwrap(model.spaceNote(for: rt)).contains("Mac 还剩：3.0 GiB"))
        model.desktopCapacity[key] = .macSpace(requiredBytes: 6 << 30, target: .accountDisk)
        XCTAssertTrue(try XCTUnwrap(model.spaceNote(for: rt)).contains("Mac 还剩：4.0 GiB"))
        model.desktopCapacity[key] = .accountSpace(requiredBytes: 1, requiredInodes: 5120, shortfall: .inodes)
        XCTAssertTrue(try XCTUnwrap(model.spaceNote(for: rt)).contains("小文件"))
    }

    /// #614: 概览 names the disk that is actually full, and never boots an environment to find out.
    func testOverviewSpaceNoteFollowsTheRunningEnvironment() async throws {
        let h = try InstallHarness()
        defer { h.close() }
        let rt = h.rt, model = h.model
        let exit = OSAllocatedUnfairLock(initialState: Int32(120))
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let mac = OSAllocatedUnfairLock(initialState: UInt64(80 << 30))
        model.store.availableBytes = { _ in mac.withLock { $0 } }
        model.refreshHostDiskSpace()
        rt.desktopApps.guestSpaceExec = { _, command, _ in
            XCTAssertEqual(command.last, "free")
            calls.withLock { $0 += 1 }
            return exit.withLock { $0 }
        }
        func read(_ code: Int32) async -> String? {
            exit.withLock { $0 = code }
            await rt.refreshGuestSpace()
            return model.spaceNote(for: rt)
        }

        XCTAssertNil(model.spaceNote(for: rt), "nothing shows before the first reading")
        var note = await read(120)
        XCTAssertNil(note, "plenty of space takes no room")
        note = await read(40)
        XCTAssertNil(note, "exactly 2 GiB is still enough")
        note = await read(28)
        XCTAssertEqual(note, "环境内还剩：0.8 GiB\nMac 还剩：80.0 GiB\n请在此环境的终端或浏览器中清理文件。")
        note = await read(44)
        XCTAssertTrue(try XCTUnwrap(note).contains("2.4 GiB"), "the note stays until 2.5 GiB")
        note = await read(45)
        XCTAssertNil(note)

        // 137 is a killed command, not 11.7 GiB.
        for code: Int32 in [2, 137] {
            note = await read(code)
            XCTAssertTrue(try XCTUnwrap(note).hasPrefix("环境内还剩：暂时无法获取\nMac 还剩：80.0 GiB\n"), "\(code)")
        }

        mac.withLock { $0 = 3 << 30 }
        model.refreshHostDiskSpace()
        note = await read(101)
        XCTAssertEqual(note, "环境内还剩：20.5 GiB\nMac 还剩：3.0 GiB\n请清理 Mac 上的文件。")
        note = await read(20)
        XCTAssertEqual(note, "环境内还剩：不足 0.1 GiB\nMac 还剩：3.0 GiB\n两边都要清理，请先清理 Mac。")
        mac.withLock { $0 = 80 << 30 }
        model.refreshHostDiskSpace()

        // A failed Claude install explains itself even above the general limit.
        note = await read(50)
        XCTAssertNil(note)
        model.desktopCapacity[ObjectIdentifier(rt)] = .accountSpace(requiredBytes: 4 << 30, requiredInodes: 1, shortfall: .bytes)
        XCTAssertTrue(try XCTUnwrap(model.spaceNote(for: rt)).hasPrefix("环境内还剩：3.0 GiB\n"))
        model.desktopCapacity[ObjectIdentifier(rt)] = nil

        // An operation owns the environment: no probe.
        let permit = try XCTUnwrap(rt.beginOperation(.desktopApps))
        let before = calls.withLock { $0 }
        await rt.refreshGuestSpace()
        rt.finishOperation(permit)
        XCTAssertEqual(calls.withLock { $0 }, before)

        // Shut down: the old reading is dropped, nothing boots, and only a full Mac still shows.
        _ = await read(28)
        rt.teardown(error: nil)
        rt.onStartVMForTesting = { _, _, _ in XCTFail("unexpected boot"); return true }
        await rt.refreshGuestSpace()
        XCTAssertEqual(calls.withLock { $0 }, before + 1)
        XCTAssertNil(model.spaceNote(for: rt))
        rt.upgradeRetryLock = .skipNextOrdinaryBoot(target: "test", ordinaryBootActive: false)
        XCTAssertEqual(model.spaceNote(for: rt), "环境内还剩：暂时无法获取\nMac 还剩：80.0 GiB\n启动此环境后，请在终端或浏览器中清理文件。")
        rt.upgradeRetryLock = nil
        mac.withLock { $0 = 3 << 30 }
        model.refreshHostDiskSpace()
        XCTAssertEqual(model.spaceNote(for: rt), "环境内还剩：暂时无法获取\nMac 还剩：3.0 GiB\n请清理 Mac 上的文件。")
    }

    func testMacSpaceRecoveryViaAutoRecheckAllowsRetryWithoutRestart() async throws {
        let harness = try await InstallHarness.ready()
        defer { harness.close() }

        let macFull = OSAllocatedUnfairLock(initialState: true)
        harness.model.store.desktopCatalog.artifacts.hostSpaceOverride = { target, bytes in
            if macFull.withLock({ $0 }) {
                throw DesktopSpaceFailure.macSpace(requiredBytes: bytes, target: target)
            }
        }
        harness.rt.desktopApps.guestSpaceExec = { _, _, _ in 0 }

        // First attempt fails with Mac space insufficient.
        let preflight = harness.servePreflightAbsent()
        harness.model.openDesktop(harness.rt, replacing: harness.selection)
        try await preflight.value
        try await eventually { harness.model.capacityWarning(for: harness.rt) != nil }

        let warning = try XCTUnwrap(harness.model.capacityWarning(for: harness.rt))
        guard case .macSpace(let requiredBytes, _) = warning else {
            return XCTFail("Expected .macSpace, got \(warning)")
        }
        XCTAssertEqual(requiredBytes, DesktopSpaceBudget.minimumBytes + DesktopSpaceBudget.hostHeadroomBytes)
        let blockedRow = try XCTUnwrap(harness.model.desktopRow(for: harness.rt))
        XCTAssertEqual(blockedRow.spec.open, .disabled)
        XCTAssertTrue(blockedRow.spec.text.hasPrefix("Mac 空间不足"))
        XCTAssertTrue(try XCTUnwrap(blockedRow.spec.note).contains("Mac"))

        // Auto-recheck keeps warning while Mac space is still full, then clears once freed.
        let recheck = Task { @MainActor in
            await harness.model.recheckDesktopCapacity(harness.rt, warning: warning, retryDelay: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(harness.model.capacityWarning(for: harness.rt), warning)

        macFull.withLock { $0 = false }
        await recheck.value
        XCTAssertNil(harness.model.capacityWarning(for: harness.rt))
        XCTAssertEqual(harness.model.desktopRow(for: harness.rt)?.spec.open, .firstInstall)

        // Retry directly without restarting App -> install and launch succeed.
        try await harness.retryInstallAndAssertSuccess()
    }

    func testAccountSpaceRecoveryViaAutoRecheckAllowsRetryWithoutRestart() async throws {
        for (exitCode, expectedShortfall, expectedPrefix) in [
            (Int32(10), DesktopSpaceFailure.AccountShortfall.bytes, "环境内空间不足"),
            (Int32(11), DesktopSpaceFailure.AccountShortfall.inodes, "环境内可用文件数不足")
        ] {
            let harness = try await InstallHarness.ready()
            defer { harness.close() }

            let currentExit = OSAllocatedUnfairLock(initialState: exitCode)
            harness.model.store.desktopCatalog.artifacts.hostSpaceOverride = { _, _ in }
            harness.rt.desktopApps.guestSpaceExec = { _, _, _ in currentExit.withLock { $0 } }

            let preflight = harness.servePreflightAbsent()
            harness.model.openDesktop(harness.rt, replacing: harness.selection)
            try await preflight.value
            try await eventually { harness.model.capacityWarning(for: harness.rt) != nil }

            let warning = try XCTUnwrap(harness.model.capacityWarning(for: harness.rt))
            guard case .accountSpace(_, _, let shortfall) = warning else {
                return XCTFail("Expected .accountSpace, got \(warning)")
            }
            XCTAssertEqual(shortfall, expectedShortfall)
            let blockedRow = try XCTUnwrap(harness.model.desktopRow(for: harness.rt))
            XCTAssertEqual(blockedRow.spec.open, .disabled)
            XCTAssertTrue(blockedRow.spec.text.hasPrefix(expectedPrefix), blockedRow.spec.text)
            XCTAssertTrue(try XCTUnwrap(blockedRow.spec.note).contains("此环境"))

            let recheck = Task { @MainActor in
                await harness.model.recheckDesktopCapacity(harness.rt, warning: warning, retryDelay: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(harness.model.capacityWarning(for: harness.rt), warning)

            // Free space/inodes inside the account -> auto-recheck clears warning.
            currentExit.withLock { $0 = 0 }
            await recheck.value
            XCTAssertNil(harness.model.capacityWarning(for: harness.rt))
            XCTAssertEqual(harness.model.desktopRow(for: harness.rt)?.spec.open, .firstInstall)

            // Retry directly without restarting App -> succeeds.
            try await harness.retryInstallAndAssertSuccess()
        }
    }

    func testSpaceCheckFailureTransitionsAndRecoversViaAutoRecheck() async throws {
        let harness = try await InstallHarness.ready()
        defer { harness.close() }

        enum GuestProbeState { case throwError, lowInodes, ok }
        let probeState = OSAllocatedUnfairLock(initialState: GuestProbeState.throwError)
        harness.model.store.desktopCatalog.artifacts.hostSpaceOverride = { _, _ in }
        harness.rt.desktopApps.guestSpaceExec = { _, _, _ in
            switch probeState.withLock({ $0 }) {
            case .throwError: throw AccountBackupCoordinator.BackupError.guestFailed("exec timeout")
            case .lowInodes: return 11
            case .ok: return 0
            }
        }

        let preflight = harness.servePreflightAbsent()
        harness.model.openDesktop(harness.rt, replacing: harness.selection)
        try await preflight.value
        try await eventually { harness.model.capacityWarning(for: harness.rt) != nil }

        let initialWarning = try XCTUnwrap(harness.model.capacityWarning(for: harness.rt))
        guard case .checkFailed(target: .account) = initialWarning else {
            return XCTFail("Expected .checkFailed(.account), got \(initialWarning)")
        }
        XCTAssertEqual(harness.model.desktopRow(for: harness.rt)?.spec.text, "空间检测失败")

        // Recheck recovers from check failure into actual inode shortage, updating the warning.
        probeState.withLock { $0 = .lowInodes }
        await harness.model.recheckDesktopCapacity(harness.rt, warning: initialWarning, retryDelay: .milliseconds(20))
        let updatedWarning = try XCTUnwrap(harness.model.capacityWarning(for: harness.rt))
        guard case .accountSpace(_, _, .inodes) = updatedWarning else {
            return XCTFail("Expected transition to .accountSpace(.inodes), got \(updatedWarning)")
        }

        // Free inodes -> recheck clears warning -> retry succeeds without restarting App.
        probeState.withLock { $0 = .ok }
        await harness.model.recheckDesktopCapacity(harness.rt, warning: updatedWarning, retryDelay: .milliseconds(20))
        XCTAssertNil(harness.model.capacityWarning(for: harness.rt))
        try await harness.retryInstallAndAssertSuccess()
    }

    func testLowSpaceWhenOpeningCurrentVersionDirectly() async throws {
        try await checkLowSpaceOpeningCurrentVersion(afterFailure: false)
    }

    func testLowSpaceAfterOpeningCurrentVersionDismissal() async throws {
        try await checkLowSpaceOpeningCurrentVersion(afterFailure: true)
    }

    private func checkLowSpaceOpeningCurrentVersion(afterFailure: Bool) async throws {
        let h = try InstallHarness()
        defer { h.close() }
        let rt = h.rt
        rt.teardown(error: nil)
        let directory = rt.paths.accountDir(rt.id)
        var record = try XCTUnwrap(DesktopAppRegistration.read(in: directory))
        record.apps = [.init(version: "1.0", digest: String(repeating: "b", count: 64))]
        try record.write(in: directory)
        rt.desktopApps.refreshRegistration()
        h.model.store.availableBytes = { _ in 1 << 30 }
        rt.onStartVMForTesting = { _, _, _ in XCTFail("unexpected boot"); return true }
        if afterFailure { h.model.desktopActions[ObjectIdentifier(rt)] = .init(failure: .upgrade) }
        h.model.requestDesktopOpen(rt)
        if afterFailure {
            guard case .desktopOpen(let prompt) = h.model.dialog, prompt.allowCurrent else {
                return XCTFail("missing version choice")
            }
            h.model.acceptDesktopOpen(prompt, install: false)
            h.model.dialog = nil
        } else if case .desktopOpen = h.model.dialog {
            return XCTFail("Unexpected version choice for a direct open")
        }
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        guard case .lowDiskSpaceStart(let target, _, .desktop) = h.model.dialog else {
            return XCTFail("missing risk prompt")
        }
        XCTAssertTrue(rt === target)
        XCTAssertNil(h.model.desktopActions[ObjectIdentifier(rt)]?.work)
    }

    func testInsufficientHeadroomDoesNotStopCurrentVMForInstall() async throws {
        let h = try await InstallHarness.ready()
        defer { h.close() }
        let vm = try XCTUnwrap(h.rt.readyVM)
        h.model.store.availableBytes = { _ in DesktopArtifactStore.minimumHostBytes - 1 }
        h.model.openDesktop(h.rt, replacing: h.selection, restartForDesktop: true)
        XCTAssertEqual(h.rt.readyVM, vm)
        XCTAssertEqual(h.rt.vmState, .running)
        XCTAssertNil(h.model.desktopActions[ObjectIdentifier(h.rt)])
        XCTAssertEqual(h.model.capacityWarning(for: h.rt),
                       .macSpace(requiredBytes: DesktopArtifactStore.minimumHostBytes, target: .accountDisk))
    }

    func testUpgradeRetryJoinsStartupRecoveryAndOpensOnce() async throws {
        let h = try InstallHarness(upgrading: true)
        defer { h.close() }
        let id = try h.markPending(kind: .upgrade)
        let rt = h.rt, guest = h.guest
        let key = ObjectIdentifier(rt)
        // Start waiting before the normal boot handshake starts its automatic reconciliation.
        let (ticks, timer) = AsyncStream<Void>.makeStream()
        defer { timer.finish() }
        var waiting = false
        h.model.openDesktop(rt, replacing: h.selection) { _ in
            waiting = true
            for await _ in ticks {}
        }
        try await eventually { waiting }
        try await h.connect(upgrading: true)
        let query = try await guest.request("desktop_status")
        XCTAssertEqual(query["job_id"]?.string, id)
        try await guest.reply(query, h.upgradeStatus(id, "running"))
        try await eventually { h.model.desktopRow(for: rt)?.spec.text == "正在更新…" }
        timer.finish() // The boot timeout must no longer cover the package job.
        let poll = try await guest.request("desktop_status")
        XCTAssertEqual(poll["job_id"]?.string, id)
        try await guest.reply(poll, h.upgradeStatus(id, "succeeded"))
        try await h.serveRecoveredOpen()
        try await eventually { h.model.desktopActions[key] == nil }
        XCTAssertNil(rt.desktopApps.presentation.pending)
        XCTAssertEqual(rt.desktopApps.presentation.installed?.digest, h.selection.variant.manifestDigest)
        try await h.assertOnlyPolicyFrames()
    }

    func testStoppedPendingInstallOpensOnceFromOverview() async throws {
        try await checkStoppedPackageRetry()
    }

    func testStoppedPendingReinstallOpensOnceFromOverview() async throws {
        let prior = try await InstallHarness.ready(upgrading: true)
        defer { prior.close() }
        let removal = Task { try await prior.rt.desktopApps.uninstall() }
        defer { removal.cancel() }
        try await prior.guest.completeUninstall()
        try await removal.value
        XCTAssertNil(prior.rt.desktopApps.presentation.installed)
        // Simulate the next installation being interrupted after the host persisted its job.
        let id = try prior.markPending(kind: .install)
        prior.rt.teardown(error: nil)
        let h = try InstallHarness(model: prior.model, rt: prior.rt, selection: prior.selection,
                                   advanceIndex: prior.advanceIndex, stopped: true)
        defer { h.closeChannel() }
        try await checkStoppedPackageRetry(h, id: id, upgrading: false)
    }

    func testStoppedPendingUpgradeOpensOnceFromOverview() async throws {
        try await checkStoppedPackageRetry(upgrading: true)
    }

    private func confirmStoppedRetry(_ h: InstallHarness, upgrading: Bool = false) async throws {
        let rt = h.rt, model = h.model, key = ObjectIdentifier(rt)
        XCTAssertEqual(rt.vmState, .stopped)
        XCTAssertTrue(model.desktopRowVisible(for: rt))
        let row = try XCTUnwrap(model.desktopRow(for: rt)?.spec)
        XCTAssertNil(row.remedy)
        if upgrading {
            XCTAssertTrue(row.canUpdate)
            model.desktopCoordinator.requestDesktopUpdate(rt)
        } else {
            XCTAssertEqual(row.open, .firstInstall)
            model.requestDesktopOpen(rt)
        }
        guard case .desktopOpen(let prompt) = model.dialog else { return XCTFail("Missing confirmation") }
        XCTAssertEqual(prompt.kind, upgrading ? .chooseUpdate : .firstInstall)
        XCTAssertEqual(prompt.selection, h.selection)
        XCTAssertEqual(rt.vmState, .stopped)
        model.dialog = nil
        model.acceptDesktopOpen(prompt, install: true)
        try await eventually { model.desktopActions[key]?.progressText == "正在准备安装环境…" }
        XCTAssertEqual(rt.vmState, .running)
        try await h.connect(upgrading: upgrading)
    }

    private func checkStoppedPackageRetry(upgrading: Bool = false) async throws {
        let id = DesktopGuest.newID()
        let h = try InstallHarness(upgrading: upgrading, pendingJob: id, stopped: true)
        defer { h.close() }
        try await checkStoppedPackageRetry(h, id: id, upgrading: upgrading)
    }

    private func checkStoppedPackageRetry(_ h: InstallHarness, id: String, upgrading: Bool) async throws {
        let rt = h.rt, model = h.model, key = ObjectIdentifier(rt)
        try await confirmStoppedRetry(h, upgrading: upgrading)
        let query = try await h.guest.request("desktop_status")
        XCTAssertEqual(query["job_id"]?.string, id)
        try await h.guest.reply(query, h.packageStatus(id, "succeeded", upgrading: upgrading))
        try await eventually { rt.desktopApps.presentation.pending == nil }
        XCTAssertEqual(rt.desktopApps.presentation.installed?.digest, h.selection.variant.manifestDigest)
        XCTAssertNil(model.desktopActions[key]?.failure, "Unexpected failure: \(String(describing: model.desktopActions[key]?.failure))")
        try await h.serveRecoveredOpen()
        try await eventually { model.desktopActions[key] == nil }
        try await h.assertOnlyPolicyFrames()
    }

    func testStoppedInstallPreservesFailureAndRetriesSameJob() async throws {
        let id = DesktopGuest.newID()
        let h = try InstallHarness(pendingJob: id, stopped: true)
        defer { h.close() }
        let rt = h.rt, key = ObjectIdentifier(rt)
        try await confirmStoppedRetry(h)
        let query = try await h.guest.request("desktop_status")
        XCTAssertEqual(query["job_id"]?.string, id)
        try await h.guest.reply(query, h.packageStatus(id, "failed", upgrading: false))
        try await eventually { rt.operation == nil && h.model.desktopActions[key]?.work == nil }
        XCTAssertEqual(rt.desktopApps.presentation.pending, .install)
        XCTAssertEqual(h.model.desktopRow(for: rt)?.spec.open, .firstInstall)
        try await h.assertOnlyPolicyFrames()
        h.model.requestDesktopOpen(rt)
        guard case .desktopOpen(let prompt) = h.model.dialog else { return XCTFail("Missing retry confirmation") }
        h.model.dialog = nil
        h.model.acceptDesktopOpen(prompt, install: true)
        let retry = try await h.guest.request("desktop_status")
        XCTAssertEqual(retry["job_id"]?.string, id)
        try await h.guest.reply(retry, h.packageStatus(id, "succeeded", upgrading: false))
        try await h.serveRecoveredOpen()
        try await eventually { h.model.desktopActions[key] == nil }
        try await h.assertOnlyPolicyFrames()
    }

    func testStoppedInstallWaitsForNetworkAfterRecovery() async throws {
        let id = DesktopGuest.newID()
        let h = try InstallHarness(pendingJob: id, stopped: true)
        defer { h.close() }
        let rt = h.rt, key = ObjectIdentifier(rt)
        try await confirmStoppedRetry(h)
        let query = try await h.guest.request("desktop_status")
        rt.holdForUser = true
        rt.desktopApps.permissionChanged()
        try await h.guest.reply(query, h.packageStatus(id, "succeeded", upgrading: false))
        try await eventually { rt.desktopApps.presentation.pending == nil && rt.operation == nil }
        try await h.assertOnlyPolicyFrames()
        XCTAssertEqual(h.model.desktopActions[key]?.work, .opening)
        rt.holdForUser = false
        rt.desktopApps.permissionChanged()
        try await h.serveRecoveredOpen()
        try await eventually { h.model.desktopActions[key] == nil }
        try await h.assertOnlyPolicyFrames()
    }

    func testStoppedInstallCancellationOrMismatchedDigestNeverLaunches() async throws {
        for cancelled in [true, false] {
            let id = DesktopGuest.newID()
            let h = try InstallHarness(pendingJob: id, stopped: true)
            defer { h.close() }
            let rt = h.rt, key = ObjectIdentifier(rt)
            h.model.requestDesktopOpen(rt)
            guard case .desktopOpen = h.model.dialog else { return XCTFail("Missing install confirmation") }
            h.model.dialog = nil // Cancelling the prompt leaves the VM stopped.
            XCTAssertEqual(rt.vmState, .stopped)
            XCTAssertEqual(rt.desktopApps.presentation.pending, .install)
            try await confirmStoppedRetry(h)
            let query = try await h.guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, id)
            var done = h.packageStatus(id, "succeeded", upgrading: false)
            if cancelled {
                h.model.desktopActions[key] = nil
            } else {
                done.merge(h.installedSnapshot(version: h.selection.app.version)) { _, new in new }
            }
            try await h.guest.reply(query, done)
            try await eventually { rt.operation == nil && h.model.desktopActions[key]?.work == nil }
            if cancelled { XCTAssertNil(h.model.desktopActions[key]) }
            else { XCTAssertEqual(h.model.desktopActions[key]?.failure, .install) }
            try await h.assertOnlyPolicyFrames()
        }
    }

    func testStoppedDirectOpenAwaitsOriginalUpgradeWithoutSubmitting() async throws {
        let id = DesktopGuest.newID()
        let h = try InstallHarness(upgrading: true, pendingJob: id, stopped: true)
        defer { h.close() }
        let rt = h.rt, key = ObjectIdentifier(rt)
        let config = try Data(contentsOf: rt.paths.configFile(rt.id))
        let disk = try Data(contentsOf: rt.paths.disk(rt.id))
        XCTAssertEqual(h.model.desktopRow(for: rt)?.spec.open, .current)
        h.model.requestDesktopOpen(rt)
        XCTAssertNil(h.model.dialog)
        try await eventually { rt.vmState == .running }
        try await h.connect(upgrading: true, initial: h.targetSnapshot())
        let query = try await h.guest.request("desktop_status")
        XCTAssertEqual(query["job_id"]?.string, id)
        // An installed snapshot is not the result of the original upgrade.
        try await h.guest.reply(query, h.upgradeStatus(id, "running"))
        let poll = try await h.guest.request("desktop_status")
        XCTAssertEqual(poll["job_id"]?.string, id)
        XCTAssertEqual(h.model.desktopActions[key]?.work, .opening)
        try await h.guest.reply(poll, h.upgradeStatus(id, "succeeded"))
        try await h.serveRecoveredOpen()
        try await eventually { h.model.desktopActions[key] == nil }
        XCTAssertNil(rt.desktopApps.pendingInstall)
        XCTAssertEqual(rt.desktopApps.presentation.installed?.digest, h.selection.variant.manifestDigest)
        XCTAssertEqual(try Data(contentsOf: rt.paths.configFile(rt.id)), config)
        XCTAssertEqual(try Data(contentsOf: rt.paths.disk(rt.id)), disk)
        try await h.assertOnlyPolicyFrames()
    }

    func testDirectOpenUsesRecoveredVersionWhenIndexHasNewerRelease() async throws {
        try await checkDirectOpenOfInstalledVersion(.newer)
    }

    func testDirectOpenUsesRecoveredVersionWhenIndexExpired() async throws {
        try await checkDirectOpenOfInstalledVersion(.expired)
    }

    func testDirectOpenUsesRecoveredVersionWhenIndexUnreadable() async throws {
        try await checkDirectOpenOfInstalledVersion(.unreadable)
    }

    private enum IndexCondition { case newer, expired, unreadable }

    private func checkDirectOpenOfInstalledVersion(_ condition: IndexCondition) async throws {
        // Compare against an already settled installation of the exact same build.
        let expected = condition == .newer
            ? DesktopAppRegistration.Installed(version: "1.5", digest: DesktopAppRules.digest(InstallHarness.intermediateManifest))
            : DesktopAppRegistration.Installed(version: "1:2.0~rc1-1", digest: Self.manifestDigest)
        for recovering in [false, true] {
            let id = recovering ? DesktopGuest.newID() : nil
            let h = try InstallHarness(upgrading: true, pendingJob: id, stopped: true,
                                       installed: recovering ? nil : expected)
            defer { h.close() }
            let rt = h.rt, catalog = rt.store.desktopCatalog
            await catalog.startupSweep?.value
            switch condition {
            case .newer: XCTAssertEqual(catalog.index?.apps.first?.version, h.selection.app.version)
            case .expired:
                catalog.artifacts.now = { Date().addingTimeInterval(7200) }
                catalog.reload()
                XCTAssertEqual(catalog.indexReadError, .expired)
            case .unreadable:
                try FileOps.writeAtomically(Data("invalid".utf8), to: rt.paths.appIndexFile, mode: 0o600)
                catalog.reload()
                XCTAssertNil(catalog.index)
            }
            XCTAssertNotNil(catalog.revocations)
            XCTAssertEqual(h.model.desktopRow(for: rt)?.spec.open, .current)
            h.model.requestDesktopOpen(rt)
            XCTAssertNil(h.model.dialog)
            try await eventually { rt.vmState == .running }
            let installed = h.installedSnapshot(version: expected.version, digest: expected.digest)
            try await h.connect(upgrading: true, initial: installed)
            if let id {
                let query = try await h.guest.request("desktop_status")
                XCTAssertEqual(query["job_id"]?.string, id)
                var result = h.upgradeStatus(id, "succeeded")
                result.merge(installed) { _, new in new }
                try await h.guest.reply(query, result)
                try await eventually { rt.operation == nil && rt.desktopApps.pendingInstall == nil }
                XCTAssertNil(h.model.desktopActions[ObjectIdentifier(rt)]?.failure)
            }
            try await h.serveRecoveredOpen(snapshot: installed)
            try await eventually { h.model.desktopActions[ObjectIdentifier(rt)] == nil }
            XCTAssertNil(rt.desktopApps.pendingInstall)
            XCTAssertEqual(rt.desktopApps.presentation.installed, expected)
            try await h.assertOnlyPolicyFrames()
        }
    }

    func testDirectOpenRechecksRevocationsAndManifestAfterRecovery() async throws {
        for revoke in [false, true] {
            let id = DesktopGuest.newID()
            let h = try InstallHarness(upgrading: true, pendingJob: id, stopped: true)
            defer { h.close() }
            let rt = h.rt
            h.model.requestDesktopOpen(rt)
            try await eventually { rt.vmState == .running }
            try await h.connect(upgrading: true, initial: h.targetSnapshot())
            let query = try await h.guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, id)
            if revoke {
                try h.advanceIndex(true)
                rt.store.desktopCatalog.reload()
            }
            try await h.guest.reply(query, h.upgradeStatus(id, "succeeded"))
            let check = try await h.guest.request("desktop_status")
            XCTAssertNil(check["job_id"])
            let changed = h.installedSnapshot(version: h.selection.app.version)
            try await h.guest.reply(check, revoke ? h.targetSnapshot() : changed)
            try await h.assertOnlyPolicyFrames()
            try await eventually { h.model.desktopActions[ObjectIdentifier(rt)]?.failure == .open }
            XCTAssertNil(rt.desktopApps.pendingInstall)
            XCTAssertEqual(h.model.desktopRow(for: rt)?.spec.text, revoke ? "此版本已停用" : "无法核对已安装的版本")
            try await h.assertOnlyPolicyFrames()
        }
    }

    func testDirectOpenNeedsTheSameSuccessfulUpgradeAndLiveIntent() async throws {
        enum Scenario: CaseIterable { case background, cancelled, failed, incomplete, failedEarlier, unchanged, digest, disk, replaced, timeout }
        for scenario in Scenario.allCases {
            let id = DesktopGuest.newID()
            let h = try InstallHarness(upgrading: true, pendingJob: id, stopped: scenario != .background)
            defer { h.close() }
            let rt = h.rt, key = ObjectIdentifier(rt)
            if scenario == .timeout {
                h.model.openDesktop(rt, replacing: nil) { _ in }
                try await eventually { h.model.desktopActions[key]?.failure == .open }
            } else if scenario != .background {
                h.model.requestDesktopOpen(rt)
            }
            try await eventually { rt.vmState == .running }
            try await h.connect(upgrading: true, initial: h.targetSnapshot())
            let query = try await h.guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, id)
            var result = h.upgradeStatus(id, "succeeded")
            var expectedPending: String?
            switch scenario {
            case .cancelled: h.model.selectedID = nil
            case .failed:
                result["job"] = h.upgradeStatus(id, "failed")["job"]
            case .incomplete:
                result = h.upgradeStatus(id, "failed")
                expectedPending = id
            case .replaced: expectedPending = try h.markPending(kind: .upgrade)
            case .unchanged:
                result.merge(h.installedSnapshot()) { _, new in new }
            case .failedEarlier:
                result["job"] = h.upgradeStatus(id, "failed")["job"]
                let digest = DesktopAppRules.digest(InstallHarness.intermediateManifest)
                result.merge(h.installedSnapshot(version: "1.5", digest: digest)) { _, new in new }
            case .digest:
                result.merge(h.installedSnapshot(version: h.selection.app.version)) { _, new in new }
            case .disk: rt.config.baseDiskID = String(repeating: "c", count: 64)
            case .background, .timeout: break
            }
            try await h.guest.reply(query, result)
            try await eventually { rt.operation == nil && h.model.desktopActions[key]?.work == nil }
            let record = try DesktopAppRegistration.read(in: rt.paths.accountDir(rt.id))
            XCTAssertEqual(record?.pending?.jobID, expectedPending, "Unexpected registration for \(scenario)")
            if scenario == .incomplete {
                XCTAssertEqual(h.model.desktopRow(for: rt)?.spec.open, .chooseUpdate)
                XCTAssertEqual(h.model.desktopRow(for: rt)?.spec.text, "更新失败")
            } else if scenario == .background || scenario == .cancelled {
                XCTAssertNil(h.model.desktopActions[key])
            } else {
                XCTAssertEqual(h.model.desktopActions[key]?.failure, .open)
            }
            try await h.assertOnlyPolicyFrames()
        }
    }

    func testStoppedInstalledAppOpensWithoutInstallation() async throws {
        let h = try InstallHarness(upgrading: true, stopped: true)
        defer { h.close() }
        let rt = h.rt, key = ObjectIdentifier(rt)
        XCTAssertEqual(h.model.desktopRow(for: rt)?.spec.open, .current)
        h.model.requestDesktopOpen(rt)
        try await eventually { rt.vmState == .running }
        try await h.connect(upgrading: true)
        try await h.serveRecoveredOpen(snapshot: h.installedSnapshot())
        try await eventually { h.model.desktopActions[key] == nil }
        try await h.assertOnlyPolicyFrames()
    }

    func testRecoveredUpgradeCanRetryOpenWhenNetworkReturns() async throws {
        let h = try await InstallHarness.ready(upgrading: true)
        defer { h.close() }
        let id = try h.markPending(kind: .upgrade)
        let rt = h.rt, key = ObjectIdentifier(rt)
        h.model.openDesktop(rt, replacing: h.selection) { _ in } // Expire only the post-recovery readiness wait.
        let query = try await h.guest.request("desktop_status")
        XCTAssertEqual(query["job_id"]?.string, id)
        rt.config.network = .offline
        try await h.guest.reply(query, h.upgradeStatus(id, "succeeded"))
        try await eventually { h.model.desktopActions[key]?.failure != nil }
        XCTAssertEqual(h.model.desktopActions[key]?.failure, .open)
        XCTAssertNil(rt.desktopApps.presentation.pending)
        XCTAssertEqual(rt.desktopApps.presentation.installed?.digest, h.selection.variant.manifestDigest)
        try await h.assertOnlyPolicyFrames()
        rt.config.network = .hostDirect
        rt.desktopApps.permissionChanged()
        XCTAssertEqual(h.model.desktopRow(for: rt)?.spec.open, .current)
        h.model.requestDesktopOpen(rt)
        try await h.serveRecoveredOpen()
        try await eventually { h.model.desktopActions[key] == nil }
        try await h.assertOnlyPolicyFrames()
    }

    func testRecoveredUpgradeOpensWhenIndexExpires() async throws {
        try await checkCatalogAfterRecovery(expired: true)
    }

    func testRecoveredUpgradeOpensWhenIndexSerialChanges() async throws {
        try await checkCatalogAfterRecovery(expired: false)
    }

    private func checkCatalogAfterRecovery(expired: Bool) async throws {
        let h = try await InstallHarness.ready(upgrading: true)
        defer { h.close() }
        let id = try h.markPending(kind: .upgrade)
        let catalog = h.rt.store.desktopCatalog
        h.model.openDesktop(h.rt, replacing: h.selection)
        let query = try await h.guest.request("desktop_status")
        XCTAssertEqual(query["job_id"]?.string, id)
        if expired {
            catalog.artifacts.now = { Date().addingTimeInterval(7200) }
            catalog.reload()
            XCTAssertEqual(catalog.indexReadError, .expired)
        } else {
            try h.advanceIndex(false)
            catalog.reload()
            XCTAssertEqual(catalog.index?.serial, 2)
        }
        try await h.guest.reply(query, h.upgradeStatus(id, "succeeded"))
        try await h.serveRecoveredOpen()
        try await eventually { h.model.desktopActions[ObjectIdentifier(h.rt)] == nil }
        try await h.assertOnlyPolicyFrames()
    }

    func testRecoveryDoesNotOpenARevokedTarget() async throws {
        let h = try await InstallHarness.ready(upgrading: true)
        defer { h.close() }
        let id = try h.markPending(kind: .upgrade)
        let key = ObjectIdentifier(h.rt)
        h.model.openDesktop(h.rt, replacing: h.selection)
        let query = try await h.guest.request("desktop_status")
        XCTAssertEqual(query["job_id"]?.string, id)
        try h.advanceIndex(true)
        h.rt.store.desktopCatalog.reload()
        XCTAssertEqual(h.rt.store.desktopCatalog.revocations?.first?.version, h.selection.app.version)
        try await h.guest.reply(query, h.upgradeStatus(id, "succeeded"))
        let check = try await h.guest.request("desktop_status")
        XCTAssertNil(check["job_id"])
        try await h.guest.reply(check, h.targetSnapshot())
        try await eventually { h.model.desktopActions[key]?.failure == .open }
        XCTAssertNil(h.rt.desktopApps.presentation.pending)
        XCTAssertEqual(h.model.desktopRow(for: h.rt)?.spec.text, "此版本已停用")
        try await h.assertOnlyPolicyFrames()
    }

    func testRecoveryOfEarlierVersionContinuesConfirmedUpgrade() async throws {
        // The pending job must protect the intermediate bundle during the startup cache sweep.
        let id = DesktopGuest.newID()
        let h = try InstallHarness(upgrading: true, pendingJob: id)
        defer { h.close() }
        let rt = h.rt, guest = h.guest
        rt.desktopApps.guestSpaceExec = { _, _, _ in 0 }
        h.model.openDesktop(rt, replacing: h.selection)
        try await h.connect(upgrading: true)
        let original = try await guest.request("desktop_status")
        XCTAssertEqual(original["job_id"]?.string, id)
        let intermediate = h.installedSnapshot(version: "1.5", digest: DesktopAppRules.digest(InstallHarness.intermediateManifest))
        var recovered = h.upgradeStatus(id, "succeeded")
        recovered.merge(intermediate) { _, new in new }
        try await guest.reply(original, recovered)
        let preflight = try await guest.request("desktop_status")
        XCTAssertNil(preflight["job_id"])
        try await guest.reply(preflight, intermediate)
        let freeze = try await guest.request("desktop_quiesce")
        let lease = try XCTUnwrap(freeze["lease_id"]?.string)
        XCTAssertNotEqual(lease, id)
        try await guest.reply(freeze, ["quiescence": guest.clear(lease)])
        let proof = try await guest.request("desktop_status")
        var old = intermediate
        old["quiescence"] = guest.clear(lease)
        try await guest.reply(proof, old)
        let submit = try await guest.request("desktop_package")
        XCTAssertEqual(submit["kind"]?.string, "upgrade")
        XCTAssertEqual(submit["job_id"]?.string, lease)
        let done = h.upgradeStatus(lease, "succeeded")
        try await guest.reply(submit, ["job": try XCTUnwrap(done["job"])])
        let status = try await guest.request("desktop_status")
        XCTAssertEqual(status["job_id"]?.string, lease)
        try await guest.reply(status, done)
        try await guest.release(lease)
        try await h.serveRecoveredOpen()
        try await eventually { h.model.desktopActions[ObjectIdentifier(rt)] == nil }
        try await h.assertOnlyPolicyFrames()
    }

    func testFailedUpgradeRetriesFromOverviewAfterAnotherInterruption() async throws {
        let h = try await InstallHarness.ready(upgrading: true)
        defer { h.close() }
        let id = try h.markPending(kind: .upgrade)
        let rt = h.rt, key = ObjectIdentifier(rt)
        let directory = rt.paths.accountDir(rt.id)
        let before = try XCTUnwrap(DesktopAppRegistration.read(in: directory))
        let reconciliation = Task { try await rt.desktopApps.reconcile() }
        defer { reconciliation.cancel() }
        let first = try await h.guest.request("desktop_status")
        try await h.guest.reply(first, h.upgradeStatus(id, "failed"))
        if case .success = await reconciliation.result { XCTFail("Accepted incomplete upgrade") }

        for state in ["failed", "succeeded"] {
            XCTAssertEqual(h.model.desktopRow(for: rt)?.spec.open, .chooseUpdate)
            XCTAssertEqual(try DesktopAppRegistration.read(in: directory), before)
            h.model.requestDesktopOpen(rt)
            guard case .desktopOpen(let prompt) = h.model.dialog else { return XCTFail("Missing update prompt") }
            h.model.dialog = nil
            h.model.acceptDesktopOpen(prompt, install: true)
            let query = try await h.guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, id)
            try await h.guest.reply(query, h.upgradeStatus(id, state))
            if state == "succeeded" {
                try await h.serveRecoveredOpen()
            }
            try await eventually { h.model.desktopActions[key] == nil }
        }
        XCTAssertNil(rt.desktopApps.presentation.pending)
        XCTAssertEqual(rt.desktopApps.presentation.installed?.version, h.selection.app.version)
    }

    func testCancellingRetryDoesNotOpenAfterBackgroundRecovery() async throws {
        let h = try InstallHarness(upgrading: true)
        defer { h.close() }
        let id = try h.markPending(kind: .upgrade)
        let key = ObjectIdentifier(h.rt)
        try await h.connect(upgrading: true)
        let query = try await h.guest.request("desktop_status")
        XCTAssertEqual(query["job_id"]?.string, id)
        h.model.openDesktop(h.rt, replacing: h.selection)
        XCTAssertEqual(h.model.desktopActions[key]?.work, .upgrading)
        await Task.yield()
        h.model.desktopActions[key] = nil
        try await h.guest.reply(query, h.upgradeStatus(id, "succeeded"))
        try await eventually { h.rt.desktopApps.presentation.pending == nil && h.rt.operation == nil }
        let ops = try await h.guest.drain()
        XCTAssertTrue(ops.allSatisfy { $0 == "desktop_policy" })
        XCTAssertNil(h.model.desktopActions[key])
    }

    func testRunningUpgradeShowsProgressAndRecognizesReconciledTarget() async throws {
        let h = try await InstallHarness.ready(upgrading: true)
        defer { h.close() }
        let id = try h.markPending(kind: .upgrade)
        let task = Task { try await h.rt.desktopApps.install(h.selection) }
        defer { task.cancel() }
        for state in ["accepted", "running", "succeeded"] {
            let query = try await h.guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, id)
            try await h.guest.reply(query, h.upgradeStatus(id, state))
            if state != "succeeded" {
                try await eventually { h.rt.desktopAppProjection.job?.state.rawValue == state }
                XCTAssertEqual(h.model.desktopRow(for: h.rt)?.spec.text, "正在更新…")
            }
        }
        try await task.value
        XCTAssertNil(h.rt.desktopApps.presentation.pending)
        let ops = try await h.guest.drain()
        XCTAssertTrue(ops.allSatisfy { $0 == "desktop_policy" })
    }

    func testTargetAlreadyInstalledDoesNotSettleUnknownUpgrade() async throws {
        let h = try await InstallHarness.ready(upgrading: true)
        defer { h.close() }
        let id = try h.markPending(kind: .upgrade)
        let retry = Task { try await h.rt.desktopApps.install(h.selection) }
        defer { retry.cancel() }
        let query = try await h.guest.request("desktop_status")
        var unknown = h.upgradeStatus(id, "unknown")
        unknown.merge(h.targetSnapshot()) { _, replacement in replacement }
        try await h.guest.reply(query, unknown)
        try await eventually { h.rt.desktopAppProjection.job?.state == .unknown }
        XCTAssertEqual(h.model.desktopRow(for: h.rt)?.spec.text, "更新失败")
        retry.cancel()
        if case .success = await retry.result { XCTFail("Settled unknown job") }
        XCTAssertEqual(h.rt.desktopApps.pendingInstall?.jobID, id)
        XCTAssertEqual(h.rt.desktopApps.presentation.installed?.version, "1.0")
    }

    func testUpgradeRetryRejectsIncompleteFailureOrDifferentTarget() async throws {
        for state in ["failed", "wrongDigest", "wrongVersion", "oldInstalled", "failedAtTarget"] {
            let h = try await InstallHarness.ready(upgrading: true)
            defer { h.close() }
            let id = try h.markPending(kind: .upgrade)
            let retry = Task { try await h.rt.desktopApps.install(h.selection) }
            defer { retry.cancel() }
            let query = try await h.guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, id)
            let success = state == "wrongDigest" || state == "wrongVersion"
            var snapshot = h.upgradeStatus(id, success ? "succeeded" : "failed")
            if state == "wrongVersion" {
                let wrong = h.installedSnapshot(digest: h.selection.variant.manifestDigest)
                snapshot.merge(wrong) { _, replacement in replacement }
            } else if state == "failedAtTarget" {
                snapshot.merge(h.targetSnapshot()) { _, replacement in replacement }
            } else if state == "wrongDigest" || state == "oldInstalled" {
                let version = state == "wrongDigest" ? h.selection.app.version : "1.0"
                snapshot.merge(h.installedSnapshot(version: version)) { _, replacement in replacement }
            }
            try await h.guest.reply(query, snapshot)
            if case .success = await retry.result { XCTFail("Accepted \(state)") }
            if state == "failed" {
                XCTAssertEqual(h.rt.desktopApps.presentation.pending, .upgrade)
                XCTAssertEqual(h.model.desktopRow(for: h.rt)?.spec.open, .chooseUpdate)
            } else if state == "oldInstalled" {
                // With no in-memory lease, a settled failure can publish the old installation.
                XCTAssertEqual(h.rt.desktopApps.presentation.installed?.version, "1.0")
                XCTAssertNil(h.rt.desktopApps.presentation.pending)
            }
        }
    }

    func testRetryReconcilesOwnPendingInstallBeforeStartingNewWork() async throws {
        let h = try await InstallHarness.ready()
        defer { h.close() }
        let rt = h.rt, key = ObjectIdentifier(rt)
        let directory = rt.paths.accountDir(rt.id)
        var record = try XCTUnwrap(DesktopAppRegistration.read(in: directory))
        let jobID = DesktopGuest.newID()
        record.pending = .init(jobID: jobID, kind: .install)
        try record.write(in: directory)
        rt.desktopApps.refreshRegistration()

        for incomplete in [true, false] {
            XCTAssertTrue(h.model.store.desktopCatalog.hasActiveDesktopInstall)
            h.model.openDesktop(rt, replacing: h.selection)
            let action = try XCTUnwrap(h.model.desktopActions[key]?.id, "retry must reach reconciliation")
            h.model.openDesktop(rt, replacing: h.selection)
            XCTAssertEqual(h.model.desktopActions[key]?.id, action)
            let query = try await h.guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, jobID)
            var snapshot = h.guest.snapshot(incomplete: incomplete)
            for field in ["device", "session", "resource"] { snapshot[field] = "ready" }
            snapshot["job"] = ["job_id": jobID, "app_id": DesktopGuest.appID,
                               "kind": "install", "state": "failed", "code": "package_failed"]
            try await h.guest.reply(query, snapshot)
            try await eventually { h.model.desktopActions[key]?.work == nil }
            XCTAssertEqual(rt.desktopApps.presentation.pending, incomplete ? .install : nil)
            XCTAssertEqual(h.model.store.desktopCatalog.hasActiveDesktopInstall, incomplete)
        }
    }

    func testFailedUpgradeWithOldVersionKeepsPendingWhenLeaseReleaseRefused() async throws {
        try await checkPackage(.failedWithLease)
    }

    func testUpgradeKeepsInstallPolicyWhileGuestStagesPackage() async throws {
        try await checkPackage(.staging)
        try await checkPackage(.stateEvent)
    }

    func testUpgradeStillWithdrawsPermissionOnInvalidation() async throws {
        for change in [PackageChange.notReady, .network, .revoked, .otherTask, .otherKind, .otherLease, .absent] {
            try await checkPackage(change)
        }
    }

    func testInstallWaitsForCompletedJobToPublishItsVersion() async throws {
        try await checkPackage(.publishing, upgrading: false)
    }

    func testUpgradeWaitsForCompletedJobToPublishItsVersion() async throws {
        try await checkPackage(.publishing)
    }

    func testCompletedJobStillRequiresValidInstallation() async throws {
        for interrupt in [Publication.offline, .revoked, .cancelled, .timeout, .wrongVersion] {
            try await checkPackage(.publishing, publication: interrupt)
        }
    }

    private enum Publication { case visible, offline, revoked, cancelled, timeout, wrongVersion }
    private enum PackageChange {
        case publishing, staging, stateEvent, notReady, network, revoked, otherTask, otherKind, otherLease, absent, failedWithLease
    }

    private func checkPackage(_ change: PackageChange, upgrading: Bool = true,
                              publication: Publication = .visible) async throws {
        let h = try await InstallHarness.ready(upgrading: upgrading)
        defer { h.close() }
        let rt = h.rt, guest = h.guest
        rt.desktopApps.guestSpaceExec = { _, _, _ in 0 }
        func revoke() throws {
            let file = rt.paths.appIndexStateFile
            var ledger = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            ledger["revoked"] = [["id": DesktopGuest.appID, "version": h.selection.app.version]]
            try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: ledger), to: file, mode: 0o600)
            rt.store.desktopCatalog.reload()
            XCTAssertEqual(rt.store.desktopCatalog.revocations?.first?.version, h.selection.app.version)
            rt.desktopApps.catalogChanged()
        }
        if publication == .timeout { rt.desktopApps.packageTimeout = .seconds(1) }
        let install = Task { try await rt.desktopApps.install(h.selection) }
        defer { install.cancel() }
        let status = try await guest.request("desktop_status")
        var old = upgrading ? h.installedSnapshot() : guest.snapshot(installed: false)
        for field in ["device", "session", "resource"] { old[field] = "ready" }
        try await guest.reply(status, old)
        let freeze = try await guest.request("desktop_quiesce")
        let lease = try XCTUnwrap(freeze["lease_id"]?.string)
        if change == .otherLease {
            try await guest.reply(freeze, ["quiescence": guest.clear(DesktopGuest.newID())])
            try await guest.release(lease)
            if case .success = await install.result { XCTFail("Accepted an unrelated lease") }
            XCTAssertNil(rt.desktopApps.presentation.pending)
            return
        }
        try await guest.reply(freeze, ["quiescence": guest.clear(lease)])
        let proof = try await guest.request("desktop_status")
        old["quiescence"] = guest.clear(lease)
        try await guest.reply(proof, old)
        let submit = try await guest.request("desktop_package")
        let kind = upgrading ? "upgrade" : "install"
        XCTAssertEqual(submit["kind"]?.string, kind)
        XCTAssertEqual(submit["job_id"]?.string, lease)
        let job = ["job_id": lease, "app_id": DesktopGuest.appID, "kind": kind, "state": "running"]
        try await guest.reply(submit, ["job": job])
        let query = try await guest.request("desktop_status")
        var snap = guest.snapshot(incomplete: change != .absent)
        for field in ["device", "session", "resource"] { snap[field] = "ready" }
        if change == .stateEvent {
            var event = snap
            event.removeValue(forKey: "focus")
            event["event"] = "desktop_state"
            event["guestd_boot_id"] = h.boot
            event["client_session_id"] = try XCTUnwrap(submit["client_session_id"]?.string)
            event["session_generation"] = 1
            event["policy_generation"] = try XCTUnwrap(submit["policy_generation"]?.uint64)
            rt.guest.handle(try JSONSerialization.data(withJSONObject: event))
            XCTAssertEqual(rt.desktopAppProjection.installed?.install, .incomplete)
        }
        snap["job"] = job
        switch change {
        case .publishing:
            snap["job"] = job.merging(["state": "succeeded"]) { _, new in new }
        case .notReady: snap["resource"] = "unverified"
        case .network: rt.config.network = .offline
        case .revoked:
            try revoke()
        case .otherTask:
            let dir = rt.paths.accountDir(rt.id)
            var registration = try XCTUnwrap(DesktopAppRegistration.read(in: dir))
            registration.pending = .init(jobID: DesktopGuest.newID(), kind: .upgrade)
            try registration.write(in: dir)
        case .otherKind:
            snap["job"] = job.merging(["kind": "install"]) { _, new in new }
        case .failedWithLease:
            snap = h.installedSnapshot()
            snap["job"] = job.merging(["state": "failed"]) { _, new in new }
            try await guest.reply(query, snap)
            let renew = try await guest.request("desktop_quiesce")
            XCTAssertEqual(renew["lease_id"]?.string, lease)
            try await guest.reply(renew, ["quiescence": guest.clear(lease)])
            let release = try await guest.request("desktop_release")
            XCTAssertEqual(release["lease_id"]?.string, lease)
            try await guest.reply(release, ["ok": false, "code": "busy"])
            if case .success = await install.result { XCTFail("Accepted unsettled lease") }
            let retry = try await guest.request("desktop_status")
            XCTAssertEqual(retry["job_id"]?.string, lease)
            try await guest.reply(retry, h.upgradeStatus(lease, "failed"))
            try await eventually { rt.operation == nil }
            XCTAssertEqual(rt.desktopApps.pendingInstall?.jobID, lease)
            XCTAssertEqual(h.model.desktopRow(for: rt)?.spec.open, .chooseUpdate)
            h.model.openDesktop(rt, replacing: h.selection)
            let recovered = try await guest.request("desktop_status")
            XCTAssertEqual(recovered["job_id"]?.string, lease)
            try await guest.reply(recovered, h.upgradeStatus(lease, "succeeded"))
            try await guest.release(lease)
            try await h.serveRecoveredOpen()
            try await eventually { h.model.desktopActions[ObjectIdentifier(rt)] == nil }
            XCTAssertNil(rt.desktopApps.presentation.pending)
            return
        case .staging, .stateEvent, .otherLease, .absent: break
        }
        try await guest.reply(query, snap)
        if change == .staging || change == .stateEvent || change == .publishing {
            // A new policy before the next poll would invalidate the guest's write permit.
            let poll = try await guest.request("desktop_status", allowPolicy: change == .publishing)
            XCTAssertEqual(poll["job_id"]?.string, lease)
            var done = h.installedSnapshot(version: h.selection.app.version, digest: h.selection.variant.manifestDigest)
            switch publication {
            case .offline: rt.config.network = .offline
            case .revoked: try revoke()
            case .cancelled: install.cancel()
            case .timeout: done = snap
            case .wrongVersion: done = h.installedSnapshot()
            case .visible: break
            }
            done["job"] = job.merging(["state": "succeeded"]) { _, new in new }
            try await guest.reply(poll, done)
            if publication != .visible {
                do {
                    try await install.value
                    XCTFail("Accepted invalid result: \(publication)")
                } catch is CancellationError {
                    XCTAssertEqual(publication, .cancelled)
                } catch DesktopAppError.packageFailed {
                    XCTAssertNotEqual(publication, .cancelled)
                }
                XCTAssertNotNil(rt.desktopApps.presentation.pending)
                return
            }
            try await guest.release(lease)
            try await install.value
            XCTAssertEqual(rt.desktopApps.presentation.installed?.version, h.selection.app.version)
            return
        }
        let policy = try await guest.request("desktop_policy")
        XCTAssertEqual(policy["allow_install"]?.bool, false, "\(change)")
        XCTAssertGreaterThan(try XCTUnwrap(policy["policy_generation"]?.uint64),
                             try XCTUnwrap(submit["policy_generation"]?.uint64))
        install.cancel()
        if case .success = await install.result { XCTFail("Invalidated upgrade succeeded: \(change)") }
    }

    func testCrossAccountInstallWaitsForGuestAfterCancellationAndTimeout() async throws {
        for timeout in [false, true] {
            let h = try await InstallHarness.ready()
            defer { h.close() }
            let catalog = h.model.store.desktopCatalog
            let otherID = try XCTUnwrap(AccountID("other"))
            let config = AccountConfig(id: otherID, displayName: "Other", macAddress: "02:00:00:00:00:43",
                cpus: 2, memoryMiB: 6144, network: .offline, proxy: nil, machineIdB64: "")
            let other = h.model.added(try h.model.store.save(config))
            XCTAssertNil(other.lifecycleRefusal)
            h.model.store.availableBytes = { _ in 8 << 30 }
            h.rt.desktopApps.guestSpaceExec = { _, _, _ in 0 }
            if timeout { h.rt.desktopApps.packageTimeout = .zero }
            let install = Task { try await h.rt.desktopApps.install(h.selection) }
            defer { install.cancel() }
            let service = Task.detached { [guest = h.guest] in
                var snap = guest.snapshot(installed: false)
                for field in ["device", "session", "resource"] { snap[field] = "ready" }
                let status = try await guest.request("desktop_status")
                try await guest.reply(status, snap)
                let freeze = try await guest.request("desktop_quiesce")
                let lease = try XCTUnwrap(freeze["lease_id"]?.string)
                try await guest.reply(freeze, ["quiescence": guest.clear(lease)])
                let proof = try await guest.request("desktop_status")
                snap["quiescence"] = guest.clear(lease)
                try await guest.reply(proof, snap)
                let submit = try await guest.request("desktop_package")
                let jobID = try XCTUnwrap(submit["job_id"]?.string)
                let job = ["job_id": jobID, "app_id": DesktopGuest.appID, "kind": "install", "state": "running"]
                try await guest.reply(submit, ["job": job])
            }
            try await service.value
            XCTAssertTrue(catalog.hasActiveDesktopInstall)
            if !timeout { install.cancel() }
            if case .success = await install.result { XCTFail("unsettled job reported success") }
            XCTAssertNotNil(h.rt.desktopApps.presentation.pending)
            h.rt.desktopApps.disconnected()
            XCTAssertTrue(catalog.hasActiveDesktopInstall)
            h.model.openDesktop(other, replacing: h.selection)
            XCTAssertNil(h.model.desktopActions[ObjectIdentifier(other)])
            XCTAssertTrue(h.model.toast?.message.contains("稍后重试") == true)
            h.rt.teardown(error: "模拟异常退出")
            XCTAssertFalse(catalog.hasActiveDesktopInstall)
        }
    }

    // MARK: - Test Harness

    @MainActor
    private final class InstallHarness {
        let root: URL
        let model: AppModel
        let rt: AccountRuntime
        let selection: DesktopArtifactStore.Selection
        let guest: DesktopPackageRecoveryTests.Guest
        let fd: Int32
        let peer: PluginSocket
        let boot = DesktopGuest.newID()
        let advanceIndex: (Bool) throws -> Void

        static let intermediateManifest = Data(String(decoding: DesktopSpaceFailureTests.manifestData, as: UTF8.self)
            .replacingOccurrences(of: "1:2.0~rc1-1", with: "1.5").utf8)
        static let oldManifest = Data(String(decoding: DesktopSpaceFailureTests.manifestData, as: UTF8.self)
            .replacingOccurrences(of: "1:2.0~rc1-1", with: "1.0").utf8)

        convenience init(upgrading: Bool = false, pendingJob: String? = nil, stopped: Bool = false,
                         installed: DesktopAppRegistration.Installed? = nil) throws {
            _ = NSApplication.shared
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-space-harness-\(UUID().uuidString.prefix(8))")
            let paths = CCHPaths(root: root)
            let store = AccountStore(paths: paths, secrets: MemorySecretStore())
            try store.prepareDirectories()

            // Sign and accept a valid index + pre-cached immutable bundle on disk.
            let signer = Curve25519.Signing.PrivateKey()
            let now = Date()
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime]
            let app: [String: Any] = [
                "id": DesktopGuest.appID,
                "name": DesktopAppUX.name,
                "version": "1:2.0~rc1-1",
                "min_app_version": "0.1.21",
                "variants": [[
                    "base_disk_id": DesktopSpaceFailureTests.baseDiskID,
                    "architecture": "arm64",
                    "manifest_sha256": DesktopSpaceFailureTests.manifestDigest,
                    "manifest_size": DesktopSpaceFailureTests.manifestData.count,
                    "artifacts": [[
                        "url": DesktopSpaceFailureTests.packageURL,
                        "size": DesktopSpaceFailureTests.artifactData.count,
                        "sha256": DesktopSpaceFailureTests.packageDigest
                    ]]
                ]]
            ]
            func signedIndex(serial: Int, revoking: Bool = false) throws -> Data {
                let payloadBytes = try JSONSerialization.data(withJSONObject: [
                    "format": "cchouse-desktop-app-index",
                    "version": 1,
                    "serial": serial,
                    "issued_at": fmt.string(from: now.addingTimeInterval(-60)),
                    "expires_at": fmt.string(from: now.addingTimeInterval(3600)),
                    "apps": revoking ? [] : [app],
                    "revoked": revoking ? [["id": DesktopGuest.appID, "version": "1:2.0~rc1-1"]] : []
                ], options: .sortedKeys)
                let signature = try signer.signature(for: Data("cchouse-desktop-app-index-v1\0".utf8) + payloadBytes)
                return try JSONSerialization.data(withJSONObject: [
                    "payload": DesktopAppRules.base64URL(payloadBytes),
                    "signatures": [[
                        "key_id": DesktopAppRules.keyID(signer.publicKey),
                        "sig": DesktopAppRules.base64URL(signature)
                    ]]
                ])
            }

            let artifactStore = DesktopArtifactStore(
                paths: paths,
                https: PluginHTTPS(testProtocol: OfflineProtocol.self),
                keys: [signer.publicKey],
                now: { now }
            )
            let advanceIndex: (Bool) throws -> Void = { revoking in
                _ = try artifactStore.accept(signedIndex(serial: 2, revoking: revoking))
            }
            let index = try artifactStore.accept(signedIndex(serial: 1))
            let selection = try artifactStore.selection(index: index, baseDiskID: DesktopSpaceFailureTests.baseDiskID, hostVersion: "0.1.30")
            _ = try DesktopArtifactStore.prepareShare(in: paths)

            // Populate immutable sha256 cache directory and library.json.
            func cacheBundle(_ bytes: Data) throws {
                let shaDir = paths.appSHA256Dir.appendingPathComponent(DesktopAppRules.digest(bytes), isDirectory: true)
                try FileManager.default.createDirectory(at: shaDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try FileOps.writeAtomically(bytes, to: shaDir.appendingPathComponent("manifest.json"), mode: 0o444)
                try FileOps.writeAtomically(DesktopSpaceFailureTests.artifactData, to: shaDir.appendingPathComponent(DesktopSpaceFailureTests.packageDigest + ".deb"), mode: 0o444)
                XCTAssertEqual(chmod(shaDir.path, 0o555), 0)
            }
            try cacheBundle(DesktopSpaceFailureTests.manifestData)
            if upgrading {
                try cacheBundle(Self.oldManifest)
                if pendingJob != nil || installed != nil { try cacheBundle(Self.intermediateManifest) }
            }
            let libraryBytes = try JSONSerialization.data(withJSONObject: [
                "version": 1,
                "entries": [[
                    "id": DesktopGuest.appID,
                    "name": DesktopAppUX.name,
                    "state": "cached",
                    "bundles": [[
                        "app_version": "1:2.0~rc1-1",
                        "base_disk_id": DesktopSpaceFailureTests.baseDiskID,
                        "manifest_sha256": DesktopSpaceFailureTests.manifestDigest
                    ]]
                ]]
            ])
            try FileOps.writeAtomically(libraryBytes, to: paths.appLibraryFile, mode: 0o600)

            // Create account with matching desktopDiskID and admitted registration.
            let id = try XCTUnwrap(AccountID("spaceacct"))
            let config = AccountConfig(
                id: id, displayName: "Space Account", macAddress: "02:00:00:00:00:42",
                cpus: 2, memoryMiB: 6144, network: .hostDirect, proxy: nil,
                machineIdB64: "", baseDiskID: DesktopSpaceFailureTests.baseDiskID
            )
            _ = try store.save(config)
            let diskURL = paths.disk(id)
            try Data(count: 4096).write(to: diskURL)
            let disk = try DesktopDiskIdentity(disk: diskURL)
            var registration = DesktopAppRegistration(disk: disk, neverAdmitted: false)
            if upgrading {
                registration.apps = [installed ?? .init(version: "1.0", digest: DesktopAppRules.digest(Self.oldManifest))]
            }
            if let pendingJob {
                registration.pending = .init(jobID: pendingJob, kind: upgrading ? .upgrade : .install)
            }
            try registration.write(in: paths.accountDir(id), root: root)

            let model = try AppModel(paths: paths, secrets: MemorySecretStore())
            model.desktopHostVersion = { "0.1.30" }
            model.store.desktopCatalog.artifacts = artifactStore
            model.store.desktopCatalog.reload()
            let rt = try XCTUnwrap(model.runtime(id))
            model.selectedID = id
            try self.init(model: model, rt: rt, selection: selection, advanceIndex: advanceIndex, stopped: stopped)
        }

        init(model: AppModel, rt: AccountRuntime, selection: DesktopArtifactStore.Selection,
             advanceIndex: @escaping (Bool) throws -> Void, stopped: Bool) throws {
            self.model = model
            self.rt = rt
            self.selection = selection
            self.advanceIndex = advanceIndex
            let paths = rt.paths
            root = paths.root
            let disk = try DesktopDiskIdentity(disk: paths.disk(rt.id))
            let registration = try XCTUnwrap(DesktopAppRegistration.read(in: paths.accountDir(rt.id)))
            let share = try DesktopArtifactStore.prepareShare(in: paths)
            var fds: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw PluginSocket.Failure.io }
            fd = fds[0]
            peer = try PluginSocket(fds[1])
            guest = DesktopPackageRecoveryTests.Guest(peer: peer, channel: rt.guest, boot: boot)
            let metadata = try DesktopAppMetadataShare(paths: paths, diskID: DesktopSpaceFailureTests.baseDiskID)
            let start = { [weak rt, fd] in
                guard let rt else { return }
                rt.guest.adopt(writer: SerialFDWriter(fd: fd, generation: 1))
                let vm = rt.beginStartAttempt(mode: .hostDirect, bootLabel: nil, completion: nil)
                rt.desktopApps.beginVM(vm, disk: disk, registration: registration, share: share, metadata: metadata, memoryMiB: 6144)
                rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
            }
            if stopped {
                rt.hostMemoryPressure = { .normal }
                model.store.availableBytes = { _ in 100 << 30 }
                rt.onStartVMForTesting = { _, purpose, completion in
                    XCTAssertEqual(purpose, .desktopApp)
                    start()
                    completion?(.success(()))
                    return true
                }
            } else {
                start()
            }
        }

        func installedSnapshot(version: String = "1.0", digest: String? = nil) -> [String: Any] {
            var snap = guest.snapshot(installed: true)
            snap["entries"] = [["app_id": DesktopGuest.appID, "run_state": "stopped", "has_window": false,
                                "install_state": "installed", "app_version": version,
                                "manifest_sha256": digest ?? DesktopAppRules.digest(Self.oldManifest)]]
            for field in ["device", "session", "resource"] { snap[field] = "ready" }
            return snap
        }

        static func ready(upgrading: Bool = false) async throws -> InstallHarness {
            let harness = try InstallHarness(upgrading: upgrading)
            try await harness.connect(upgrading: upgrading)
            return harness
        }

        func markPending(kind: DesktopGuest.Kind) throws -> String {
            let dir = rt.paths.accountDir(rt.id)
            var registration = try XCTUnwrap(DesktopAppRegistration.read(in: dir))
            let id = DesktopGuest.newID()
            registration.pending = .init(jobID: id, kind: kind)
            try registration.write(in: dir)
            rt.desktopApps.refreshRegistration()
            return id
        }

        func assertOnlyPolicyFrames() async throws {
            let frames = try await guest.drain()
            XCTAssertTrue(frames.allSatisfy { $0 == "desktop_policy" }, "Unexpected requests: \(frames)")
        }

        func serveRecoveredOpen(snapshot: [String: Any]? = nil) async throws {
            let status = try await guest.request("desktop_status")
            XCTAssertNil(status["job_id"])
            try await guest.reply(status, snapshot ?? targetSnapshot())
            let launch = try await guest.request("desktop_launch")
            try await guest.reply(launch, ["instance_id": DesktopGuest.newID(), "state": "running"])
        }

        func targetSnapshot() -> [String: Any] {
            installedSnapshot(version: selection.app.version, digest: selection.variant.manifestDigest)
        }

        func upgradeStatus(_ id: String, _ state: String) -> [String: Any] {
            packageStatus(id, state, upgrading: true)
        }

        func packageStatus(_ id: String, _ state: String, upgrading: Bool) -> [String: Any] {
            var snap = state == "succeeded" ? targetSnapshot() : guest.snapshot(incomplete: true)
            for field in ["device", "session", "resource"] { snap[field] = "ready" }
            snap["job"] = ["job_id": id, "app_id": DesktopGuest.appID, "kind": upgrading ? "upgrade" : "install", "state": state]
            return snap
        }

        func connect(upgrading: Bool, initial snapshot: [String: Any]? = nil) async throws {
            await model.store.desktopCatalog.startupSweep?.value
            let capabilities = [DesktopGuest.controlCapability, DesktopGuest.appsCapability]
            rt.desktopApps.receivePing([
                "guestd_boot_id": .string(boot),
                "capabilities": .array(capabilities.map { .string($0) })
            ], vm: try XCTUnwrap(rt.readyVM))
            let hello = try await guest.request("desktop_hello")
            try await guest.reply(hello, ["events": upgrading ? ["desktop_state"] : []])
            let initial = try await guest.request("desktop_status")
            var snap = upgrading ? installedSnapshot() : guest.snapshot(installed: false)
            if rt.desktopApps.presentation.pending != nil { snap = guest.snapshot(incomplete: true) }
            for field in ["device", "session", "resource"] { snap[field] = "ready" }
            try await guest.reply(initial, snapshot ?? snap)
            if rt.desktopApps.presentation.pending == nil {
                _ = try await guest.request("desktop_policy")
            }
        }

        func servePreflightAbsent() -> Task<Void, Error> {
            Task.detached { [guest = self.guest] in
                let status = try await guest.request("desktop_status")
                var snap = guest.snapshot(installed: false)
                for field in ["device", "session", "resource"] { snap[field] = "ready" }
                try await guest.reply(status, snap)
            }
        }

        func retryInstallAndAssertSuccess() async throws {
            let appVersion = selection.app.version
            let manifestDigest = selection.variant.manifestDigest
            let service = Task.detached { [guest = self.guest] in
                func readySnapshot(installed: Bool, quiescence: [String: String]? = nil, job: [String: Any]? = nil, window: String? = nil) -> [String: Any] {
                    var snap = guest.snapshot(installed: installed, quiescence: quiescence, window: window)
                    for field in ["device", "session", "resource"] { snap[field] = "ready" }
                    if installed, var entries = snap["entries"] as? [[String: Any]] {
                        entries[0]["app_version"] = appVersion
                        entries[0]["manifest_sha256"] = manifestDigest
                        snap["entries"] = entries
                    }
                    if let job { snap["job"] = job }
                    return snap
                }
                // 1. install() preflight status
                let preflight = try await guest.request("desktop_status")
                try await guest.reply(preflight, readySnapshot(installed: false))
                // 2. executePackage(): quiesce -> status(lease) -> policy -> package -> status(job) -> quiesce(renew) -> release
                let freeze = try await guest.request("desktop_quiesce")
                let lease = try XCTUnwrap(freeze["lease_id"]?.string)
                try await guest.reply(freeze, ["quiescence": guest.clear(lease)])
                let proof = try await guest.request("desktop_status")
                try await guest.reply(proof, readySnapshot(installed: false, quiescence: guest.clear(lease)))
                let submit = try await guest.request("desktop_package")
                let jobID = try XCTUnwrap(submit["job_id"]?.string)
                let job: [String: Any] = ["job_id": jobID, "app_id": DesktopGuest.appID, "kind": "install", "state": "succeeded"]
                try await guest.reply(submit, ["job": job])
                let query = try await guest.request("desktop_status")
                try await guest.reply(query, readySnapshot(installed: true, job: job))
                try await guest.release(lease)
                // 3. open() after install: status -> policy -> launch
                let openStatus = try await guest.request("desktop_status")
                try await guest.reply(openStatus, readySnapshot(installed: true))
                let launch = try await guest.request("desktop_launch")
                try await guest.reply(launch, ["instance_id": DesktopGuest.newID(), "state": "running"])
            }
            defer { service.cancel() }

            model.openDesktop(rt, replacing: selection)
            try await service.value
            let deadline = ContinuousClock.now + .seconds(3)
            while model.desktopActions[ObjectIdentifier(rt)] != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)])
            XCTAssertNil(model.capacityWarning(for: rt))
            XCTAssertEqual(rt.desktopApps.presentation.installed?.version, appVersion)
            XCTAssertFalse(model.store.desktopCatalog.hasActiveDesktopInstall)
        }

        func closeChannel() {
            rt.teardown(error: nil)
            Darwin.close(fd)
            peer.close()
        }

        func close() {
            model.shutdownControl()
            closeChannel()
            let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            while let child = entries?.nextObject() as? URL {
                if (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    _ = chmod(child.path, 0o700)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
    }

    private final class OfflineProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
        override func stopLoading() {}
    }
}

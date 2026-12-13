import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class GuestBootDiagnosisTests: XCTestCase {
    private let id = AccountID("bootdiag")!

    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-bootdiag-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func log(_ text: String) throws -> URL {
        let url = try scratch().appendingPathComponent("console.log")
        try Data(text.utf8).write(to: url)
        return url
    }

    private func damaged(_ log: URL, limit: Int = AccountRuntime.consoleTailBytes) -> Bool {
        AccountRuntime.consoleShowsFilesystemDamage(log, since: .distantPast, limit: limit)
    }

    private let normalBoot = """
        [    0.000000] Booting Linux on physical CPU 0x0000000000 [0x610f0000]
        [    0.412345] Unpacking initramfs...
        [    1.234567] EXT4-fs (vda1): mounted filesystem with ordered data mode. Quota mode: none.
        [    2.000000] systemd[1]: Started Journal Service.
        [  OK  ] Reached target Multi-User System.

        """

    func testDetectsRootFilesystemDamageMarkers() throws {
        let samples = [
            "Gave up waiting for root file system device.\nBusyBox v1.36.1 built-in shell (ash)\n(initramfs) ",
            "[    3.100000] EXT4-fs error (device vda1): ext4_lookup:1855: inode #2: comm init: deleted inode referenced: 12\n",
            "mount: mounting /dev/vda1 on /root failed: Structure needs cleaning\n",
            "Failed to mount /dev/vda1 as root file system.\n",
            "Failed to mount /dev/vda1 as root filesystem.\n",
            "[FAILED] Failed to mount sysroot.mount - /sysroot.\n",
        ]
        for text in samples {
            XCTAssertTrue(damaged(try log(normalBoot + text)), text)
        }
    }

    func testIgnoresNormalBootAndUnrelatedMountFailures() throws {
        XCTAssertFalse(damaged(try log(normalBoot)))
        let unrelated = normalBoot + """
            [FAILED] Failed to mount mnt-share.mount - /mnt/share.
            [FAILED] Failed to mount mnt-sysroot\\x2dbackup.mount - /mnt/sysroot-backup.
            Failed to mount /mnt/sysroot-backup: No such device
            Failed to mount /sysroot-old (newsysroot.mount)
            EXT4-fs (vda1): re-mounted. Quota mode: none.
            Loading initramfs... done

            """
        XCTAssertFalse(damaged(try log(unrelated)))
    }

    func testMissingOrEmptyLogKeepsOrdinaryTimeout() throws {
        let dir = try scratch()
        XCTAssertFalse(damaged(dir.appendingPathComponent("console.log")))
        XCTAssertFalse(damaged(try log("")))
        XCTAssertFalse(damaged(dir), "A directory is not a readable log")
    }

    func testReadsOnlyTheBoundedTail() throws {
        let filler = String(repeating: "[    9.999999] guest noise line without markers\n", count: 4096)
        let early = try log("EXT4-fs error (device vda1): stale early marker\n" + filler)
        XCTAssertFalse(damaged(early, limit: 16 * 1024),
                       "Markers outside the tail are not read")
        XCTAssertTrue(damaged(early, limit: 1 << 20))
        let late = try log(filler + "(initramfs) ")
        XCTAssertTrue(damaged(late, limit: 16 * 1024))
        XCTAssertGreaterThan(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: late.path)[.size] as? Int),
                             AccountRuntime.consoleTailBytes)
        XCTAssertTrue(damaged(late))
    }

    func testStartupTimeoutReportsFilesystemDamageFromConsoleLog() throws {
        let root = try scratch()
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: FileSecretStore(root: root))
        try store.prepareDirectories()
        try store.save(AccountConfig(id: id, displayName: "诊断测试", macAddress: "02:11:22:33:44:66", cpus: 2,
                                     memoryMiB: 2048, network: .offline, proxy: nil,
                                     createdAt: Date(timeIntervalSince1970: 0), machineIdB64: "AAAA"))
        let runtime = AccountRuntime(config: try store.load(id), store: store)
        defer { runtime.teardown(error: nil) }

        func timeOut(_ console: String?, timeout: AccountRuntime.GuestStartupTimeout = .ordinary,
                     since: Date? = .distantPast) throws -> Error? {
            let url = paths.logsDir(id).appendingPathComponent("console.log")
            try? FileManager.default.removeItem(at: url)
            if let console {
                try FileManager.default.createDirectory(at: paths.logsDir(id), withIntermediateDirectories: true)
                try Data(console.utf8).write(to: url)
            }
            var failure: Error?
            let instance = runtime.beginStartAttempt(mode: .offline, bootLabel: nil) { result in
                if case .failure(let error) = result { failure = error }
            }
            var deadline: (@MainActor () -> Void)?
            runtime.didStartMachine(for: instance, timeout: timeout, consoleSince: since, scheduleDeadline: { deadline = $0 }, connectGuest: {})
            try XCTUnwrap(deadline)()
            return failure
        }

        let damaged = try timeOut(normalBoot + "Structure needs cleaning\n(initramfs) ")
        XCTAssertEqual((damaged as? AccountRuntime.GuestStartupTimeout), .filesystemDamaged)
        XCTAssertEqual(runtime.guestStartupError, "账号磁盘文件系统损坏，无法正常启动。")
        XCTAssertEqual(damaged?.localizedDescription, "账号磁盘文件系统损坏，无法正常启动。")
        runtime.teardown(error: nil)

        _ = try timeOut(normalBoot)
        XCTAssertEqual(runtime.guestStartupError, "账号未响应，请重启后再试。")
        runtime.teardown(error: nil)

        _ = try timeOut(nil, timeout: .boundFixedNode)
        XCTAssertEqual(runtime.guestStartupError, "已绑定网络，账号未响应，请重启后再试。")
        runtime.teardown(error: nil)

        let boundDamaged = try timeOut("EXT4-fs error (device vda1): bad\n", timeout: .boundFixedNode)
        XCTAssertEqual((boundDamaged as? AccountRuntime.GuestStartupTimeout), .filesystemDamaged)
        runtime.teardown(error: nil)

        _ = try timeOut("(initramfs) ", since: Date().addingTimeInterval(60))
        XCTAssertEqual(runtime.guestStartupError, "账号未响应，请重启后再试。", "A log older than this boot is ignored")
        runtime.teardown(error: nil)

        _ = try timeOut("(initramfs) ", since: nil)
        XCTAssertEqual(runtime.guestStartupError, "账号未响应，请重启后再试。", "No boot time, no diagnosis")
    }

    func testIgnoresConsoleLogLeftFromAnEarlierBoot() throws {
        let url = try log("(initramfs) ")
        let bootStarted = Date()
        try FileManager.default.setAttributes([.modificationDate: bootStarted.addingTimeInterval(-30)], ofItemAtPath: url.path)
        XCTAssertFalse(AccountRuntime.consoleShowsFilesystemDamage(url, since: bootStarted))
        XCTAssertFalse(AccountRuntime.consoleShowsFilesystemDamage(url, since: nil))
        try FileManager.default.setAttributes([.modificationDate: bootStarted.addingTimeInterval(1)], ofItemAtPath: url.path)
        XCTAssertTrue(AccountRuntime.consoleShowsFilesystemDamage(url, since: bootStarted))
    }

    func testTailStaysBoundedWhileTheGuestAppends() throws {
        let limit = AccountRuntime.consoleTailBytes
        let url = try log(String(repeating: "a", count: limit + 4096))
        let tail = try XCTUnwrap(AccountRuntime.consoleTail(url, afterSeek: {
            guard let out = try? FileHandle(forWritingTo: url) else { return XCTFail("append") }
            _ = try? out.seekToEnd()
            out.write(Data(repeating: UInt8(ascii: "b"), count: 3 * limit))
            try? out.close()
        }))
        XCTAssertEqual(tail.count, limit)
        XCTAssertEqual(tail, Data(repeating: UInt8(ascii: "a"), count: limit))
        XCTAssertGreaterThan(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int), 4 * limit)
    }

    func testInvalidUTF8AtTailBoundaryStillMatchesLaterMarkers() throws {
        let url = try scratch().appendingPathComponent("console.log")
        let marker = Data("\n[    5.000000] EXT4-fs error (device vda1): bad inode\n".utf8)
        // The tail starts inside a three-byte character, followed by stray invalid bytes.
        let bytes = Data(String(repeating: "损", count: 30_000).utf8) + Data([0x80, 0xBF, 0xFE, 0xFF]) + marker
        try bytes.write(to: url)
        XCTAssertTrue(damaged(url, limit: marker.count + 4 + 2))
        XCTAssertTrue(damaged(url))
        XCTAssertFalse(damaged(try log(String(repeating: "损", count: 30_000) + "\u{FFFD}")))
    }
}

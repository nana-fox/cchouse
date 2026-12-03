import CCHCore
import CryptoKit
import Darwin
import XCTest
import libzstd
@testable import CCHouseKit

/// Real /usr/bin/tar + real libzstd, tiny stand-in base files: no mocks.
final class BaseInstallerTests: XCTestCase {
    private var root: URL!
    private var store: AccountStore!
    private var work: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-base-\(UUID().uuidString)")
        // No prepareDirectories(): it would point ~/.cchouse/run at this temp root.
        try DataLayout.prepare(root)
        store = AccountStore(paths: CCHPaths(root: root))
        for d in [store.paths.baseDir, store.paths.accountsDir, store.paths.runDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        work = FileManager.default.temporaryDirectory.appendingPathComponent("cch-base-src-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: work)
    }

    // MARK: fixtures

    private static func hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    /// raw (with a hole-friendly zero tail) + efi + manifest in `dir`.
    @discardableResult
    private func makeBase(in dir: URL, version: String = "0.1.0",
                          capabilities: [String] = ["share_bind", "netmode_dhcp", "display_scale", "claude_cache"],
                          lieAboutDisk: Bool = false, disk customDisk: Data? = nil) throws -> Data {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var disk = Data((0..<(300 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) })
        disk.append(Data(count: 2 << 20))
        if let customDisk { disk = customDisk }
        let efi = Data("efi-\(version)".utf8)
        try disk.write(to: dir.appendingPathComponent(BaseInstaller.diskName))
        try efi.write(to: dir.appendingPathComponent(BaseInstaller.efiName))
        let manifest: [String: Any] = [
            "name": "debian13-arm64", "version": version, "capabilities": capabilities,
            "disk": ["sha256": lieAboutDisk ? String(repeating: "0", count: 64) : Self.hex(disk), "size_bytes": disk.count],
            "efi": ["sha256": Self.hex(efi)],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: dir.appendingPathComponent(BaseInstaller.manifestName))
        return disk
    }

    private func tar(_ dir: URL, members: [String], to out: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-c", "-f", out.path, "-C", dir.path] + members
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    private static func zstd(_ data: Data) -> Data {
        var out = Data(count: ZSTD_compressBound(data.count))
        let n = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { i in ZSTD_compress(o.baseAddress, o.count, i.baseAddress, i.count, 3) }
        }
        precondition(ZSTD_isError(n) == 0)
        return out.prefix(n)
    }

    /// `.tar.zst` with the three files at the archive root (export-release.sh layout).
    private func makeArchive(nested: Bool = false, compress: Bool = true, version: String = "0.1.0",
                             capabilities: [String] = ["share_bind", "netmode_dhcp", "display_scale", "claude_cache"],
                             lieAboutDisk: Bool = false) throws -> URL {
        let src = work.appendingPathComponent("src-\(UUID().uuidString)")
        let filesDir = nested ? src.appendingPathComponent("cchouse-base") : src
        try makeBase(in: filesDir, version: version, capabilities: capabilities, lieAboutDisk: lieAboutDisk)
        let plain = work.appendingPathComponent("base-\(UUID().uuidString).tar")
        let members = nested ? ["cchouse-base"] : [BaseInstaller.diskName, BaseInstaller.efiName, BaseInstaller.manifestName]
        try tar(src, members: members, to: plain)
        guard compress else { return plain }
        let out = plain.appendingPathExtension("zst")
        try Self.zstd(try Data(contentsOf: plain)).write(to: out)
        return out
    }

    private func installedVersion() -> String? {
        guard let d = try? Data(contentsOf: store.paths.baseManifest),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o["version"] as? String
    }

    private func runLeftovers() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.paths.runDir.path)) ?? [])
            .filter { $0.hasPrefix(BaseInstaller.stagingPrefix) }
    }

    private func install(_ archive: URL, sha: String? = nil) throws -> BaseManifest.Release {
        try BaseInstaller(store: store).installArchive(archive, expectedSHA256: sha) { _ in }
    }

    private var installedManifestFingerprint: URL {
        store.paths.baseDir.appendingPathComponent(".verified-manifest-sha256")
    }

    private func changeFirstByte(of file: URL) throws {
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let byte = try XCTUnwrap(try handle.read(upToCount: 1)?.first)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data([byte ^ 1]))
    }

    private func assertCloneRejected(_ clone: BaseInstaller.InstalledClone, by installer: BaseInstaller,
                                     containing detail: String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await installer.verifyInstalledClone(clone)
            XCTFail("Expected rejection for \(detail)", file: file, line: line)
        } catch {
            XCTAssertTrue(error is BaseInstaller.InstalledMediaFailure, file: file, line: line)
            let message = error.localizedDescription
            XCTAssertTrue(message.contains(detail), message, file: file, line: line)
            XCTAssertTrue(message.contains("重新下载或导入运行环境"), message, file: file, line: line)
        }
    }

    // MARK: archive

    func testArchiveInstallsAtomicallyAndKeepsFilesPrivate() throws {
        let archive = try makeArchive()
        var steps: [BaseInstaller.Step] = []
        let release = try BaseInstaller(store: store).installArchive(archive, expectedSHA256: Self.hex(try Data(contentsOf: archive))) { steps.append($0) }
        XCTAssertEqual(release.version, "0.1.0")
        XCTAssertTrue(store.baseAvailable)
        XCTAssertEqual(store.baseCapabilities, BaseManifest.required)
        XCTAssertEqual(steps.last, .installing)
        XCTAssertTrue(steps.contains(.verifying(1)))
        let mode = try FileManager.default.attributesOfItem(atPath: store.paths.baseDisk.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(runLeftovers(), [])
    }

    /// 「有新版运行环境」 compares against the archive hash recorded at install time — only ever a hash
    /// that was verified before extraction; an unverified install leaves no (stale) record behind.
    func testVerifiedInstallRecordsArchiveHash() throws {
        let archive = try makeArchive()
        let sha = Self.hex(try Data(contentsOf: archive))
        _ = try install(archive, sha: sha.uppercased())
        XCTAssertEqual(store.baseArchiveSHA256, sha)
        _ = try install(try makeArchive(version: "0.1.1"))
        XCTAssertNil(store.baseArchiveSHA256)
        XCTAssertEqual(runLeftovers(), [])
    }

    func testVerifiedInstallRecordsManifestFingerprint() throws {
        let archive = try makeArchive()
        let pin = Self.hex(try Data(contentsOf: archive))
        _ = try install(archive, sha: pin)

        let manifest = try Data(contentsOf: store.paths.baseManifest)
        XCTAssertEqual(try String(contentsOf: installedManifestFingerprint, encoding: .utf8), Self.hex(manifest) + "\n")
        XCTAssertEqual(store.baseArchiveSHA256, pin)
    }

    func testInstalledCloneVerificationRejectsMediaChangesAndAllowsReinstall() async throws {
        let archive = try makeArchive()
        let pin = Self.hex(try Data(contentsOf: archive))
        let release = try install(archive, sha: pin)
        let installer = BaseInstaller(store: store)
        let original = try installer.snapshotInstalledClone()

        try changeFirstByte(of: store.paths.baseDisk)
        let diskMismatch = try installer.snapshotInstalledClone()
        XCTAssertEqual(store.baseArchiveSHA256, pin)
        let verifiedOriginal = try await installer.verifyInstalledClone(original)
        XCTAssertEqual(verifiedOriginal, release)
        await assertCloneRejected(diskMismatch, by: installer, containing: "磁盘校验失败")

        _ = try install(archive, sha: pin)
        try changeFirstByte(of: store.paths.baseEFI)
        let efiMismatch = try installer.snapshotInstalledClone()
        await assertCloneRejected(efiMismatch, by: installer, containing: "EFI 校验失败")
        _ = try install(archive, sha: pin)
        let repaired = try installer.snapshotInstalledClone()
        let verifiedRepaired = try await installer.verifyInstalledClone(repaired)
        XCTAssertEqual(verifiedRepaired, release)
        XCTAssertEqual(try Data(contentsOf: original.disk), try Data(contentsOf: repaired.disk))
        XCTAssertEqual(try Data(contentsOf: original.efi), try Data(contentsOf: repaired.efi))
    }

    func testInstalledManifestFingerprintRejectsMatchingReplacementMediaAndManifest() throws {
        let archive = try makeArchive()
        let pin = Self.hex(try Data(contentsOf: archive))
        let installer = BaseInstaller(store: store)
        _ = try install(archive, sha: pin)

        let replacement = work.appendingPathComponent("replacement")
        try makeBase(in: replacement, version: "0.1.1")
        for name in [BaseInstaller.diskName, BaseInstaller.efiName, BaseInstaller.manifestName] {
            try Data(contentsOf: replacement.appendingPathComponent(name))
                .write(to: store.paths.baseDir.appendingPathComponent(name))
        }
        XCTAssertEqual(try installer.verify(store.paths.baseDir) { _ in }.version, "0.1.1")
        XCTAssertEqual(store.baseArchiveSHA256, pin)
        XCTAssertThrowsError(try installer.snapshotInstalledClone()) {
            XCTAssertTrue(String(describing: $0).contains("manifest.json 校验失败"), "\($0)")
        }
        XCTAssertTrue(runLeftovers().isEmpty)
    }

    func testInstalledCloneVerificationAcceptsLegacyManifestWithoutFingerprint() async throws {
        let release = try install(try makeArchive(version: "0.1.0"))
        try FileManager.default.removeItem(at: installedManifestFingerprint)
        XCTAssertNil(store.baseArchiveSHA256)
        let installer = BaseInstaller(store: store)
        let clone = try installer.snapshotInstalledClone()
        let verified = try await installer.verifyInstalledClone(clone)
        XCTAssertEqual(verified, release)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedManifestFingerprint.path))
        try changeFirstByte(of: clone.efi)
        await assertCloneRejected(clone, by: installer, containing: "EFI 校验失败")
    }

    func testInstalledCloneVerificationUsesOriginalGenerationAfterBaseSwap() throws {
        let archiveA = try makeArchive(disk: Data(repeating: 0xa5, count: 4096), sparseSource: false, version: "0.1.0")
        let releaseA = try install(archiveA, sha: Self.hex(try Data(contentsOf: archiveA)))
        let installer = BaseInstaller(store: store)
        let clone = try installer.snapshotInstalledClone()
        let archiveB = try makeArchive(disk: Data(repeating: 0x5a, count: 4096), sparseSource: false, version: "0.1.1")
        let pinB = Self.hex(try Data(contentsOf: archiveB))
        let releaseB = try install(archiveB, sha: pinB)
        XCTAssertNotEqual(releaseA.diskSHA256, releaseB.diskSHA256)
        XCTAssertEqual(store.baseArchiveSHA256, pinB)
        XCTAssertEqual(store.baseInfo.version, releaseB.version)
        XCTAssertEqual(clone.base.version, releaseA.version)

        let verified = expectation(description: "Verify the clone of A while B is installed")
        store.baseLock.lock()
        defer { store.baseLock.unlock() }
        Task {
            defer { verified.fulfill() }
            do {
                let release = try await installer.verifyInstalledClone(clone)
                XCTAssertEqual(release, releaseA)
            } catch {
                XCTFail("The intact clone of A must verify after the swap: \(error)")
            }
        }
        wait(for: [verified], timeout: 5)
    }

    func testInstalledCloneCaptureRemovesPartialCopiesWhenEFICannotBeCloned() throws {
        _ = try install(try makeArchive())
        try FileManager.default.removeItem(at: store.paths.baseEFI)
        let installer = BaseInstaller(store: store)
        XCTAssertThrowsError(try installer.snapshotInstalledClone()) {
            XCTAssertTrue($0 is BaseInstaller.InstalledMediaFailure)
        }
        XCTAssertTrue(runLeftovers().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.baseDisk.path))
    }

    func testMismatchedHashKeepsPreviousRecord() throws {
        let first = try makeArchive()
        let sha = Self.hex(try Data(contentsOf: first))
        _ = try install(first, sha: sha)
        XCTAssertThrowsError(try install(try makeArchive(version: "evil"), sha: String(repeating: "0", count: 64)))
        XCTAssertEqual(store.baseArchiveSHA256, sha)
        XCTAssertEqual(installedVersion(), "0.1.0")
    }

    func testReplacesExistingBaseAndDropsOldOne() throws {
        try makeBase(in: store.paths.baseDir, version: "old", capabilities: ["share_bind"])
        XCTAssertEqual(installedVersion(), "old")
        _ = try install(try makeArchive(version: "new"))
        XCTAssertEqual(installedVersion(), "new")
        XCTAssertEqual(runLeftovers(), [])
    }

    func testNestedTopFolderAndPlainTarAccepted() throws {
        _ = try install(try makeArchive(nested: true, compress: true, version: "nested"))
        XCTAssertEqual(installedVersion(), "nested")
        _ = try install(try makeArchive(compress: false, version: "plain"))
        XCTAssertEqual(installedVersion(), "plain")
    }

    func testArchiveSHAMismatchLeavesBaseUntouched() throws {
        try makeBase(in: store.paths.baseDir, version: "keep")
        XCTAssertThrowsError(try install(try makeArchive(version: "evil"), sha: String(repeating: "a", count: 64))) { e in
            XCTAssertTrue("\(e)".contains("SHA-256 不匹配"), "\(e)")
        }
        XCTAssertEqual(installedVersion(), "keep")
        XCTAssertEqual(runLeftovers(), [])
    }

    func testTruncatedArchiveRejected() throws {
        try makeBase(in: store.paths.baseDir, version: "keep")
        let archive = try makeArchive(version: "cut")
        let data = try Data(contentsOf: archive)
        try data.prefix(data.count / 2).write(to: archive)
        XCTAssertThrowsError(try install(archive))
        XCTAssertEqual(installedVersion(), "keep")
        XCTAssertEqual(runLeftovers(), [])
    }

    func testCorruptZstdRejected() throws {
        let archive = try makeArchive()
        var data = try Data(contentsOf: archive)
        for i in stride(from: 64, to: data.count - 16, by: 97) { data[i] ^= 0x5A }
        try data.write(to: archive)
        XCTAssertThrowsError(try install(archive))
        XCTAssertFalse(store.baseAvailable)
        XCTAssertEqual(runLeftovers(), [])
    }

    func testOldManifestWithoutRequiredCapabilitiesRejected() throws {
        XCTAssertThrowsError(try install(try makeArchive(capabilities: ["share_bind"]))) { e in
            XCTAssertEqual(e as? BaseManifest.ManifestError, .lacksCapabilities(["claude_cache", "display_scale", "netmode_dhcp"]))
        }
        // v0.1.0-beta bases also lack 1x / 2x display scale.
        XCTAssertThrowsError(try install(try makeArchive(capabilities: ["share_bind", "netmode_dhcp"]))) { e in
            XCTAssertEqual(e as? BaseManifest.ManifestError, .lacksCapabilities(["claude_cache", "display_scale"]))
        }
        XCTAssertFalse(store.baseAvailable)
    }

    func testV011BaseWithoutClaudeCacheIsOutdated() throws {
        let archive = try makeArchive(version: "0.1.1", capabilities: ["share_bind", "netmode_dhcp", "display_scale"])
        XCTAssertThrowsError(try install(archive)) {
            XCTAssertEqual($0 as? BaseManifest.ManifestError, .lacksCapabilities(["claude_cache"]))
        }
        XCTAssertFalse(store.baseAvailable)
    }

    func testDiskNotMatchingManifestRejected() throws {
        XCTAssertThrowsError(try install(try makeArchive(lieAboutDisk: true))) { e in
            XCTAssertTrue("\(e)".contains("磁盘校验失败"), "\(e)")
        }
        XCTAssertFalse(store.baseAvailable)
        XCTAssertEqual(runLeftovers(), [])
    }

    func testNonBaseArchiveRejected() throws {
        let src = work.appendingPathComponent("junk")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: src.appendingPathComponent("readme.txt"))
        let out = work.appendingPathComponent("junk.tar")
        try tar(src, members: ["readme.txt"], to: out)
        XCTAssertThrowsError(try install(out)) { e in XCTAssertTrue("\(e)".contains("这不是运行环境"), "\(e)") }
        let garbage = work.appendingPathComponent("garbage.tar.zst")
        try Data(repeating: 7, count: 4096).write(to: garbage)
        XCTAssertThrowsError(try install(garbage))
        XCTAssertFalse(store.baseAvailable)
        XCTAssertEqual(runLeftovers(), [])
    }

    func testCancelLeavesNothing() throws {
        try makeBase(in: store.paths.baseDir, version: "keep")
        let inst = BaseInstaller(store: store)
        inst.cancel()
        XCTAssertThrowsError(try inst.installArchive(try makeArchive(), expectedSHA256: nil) { _ in }) { e in
            XCTAssertEqual(e as? BaseInstaller.Failure, .cancelled)
        }
        // Cancel mid-verify (from the progress callback) as the UI would.
        let inst2 = BaseInstaller(store: store)
        XCTAssertThrowsError(try inst2.installArchive(try makeArchive(), expectedSHA256: nil) { step in
            if case .verifying = step { inst2.cancel() }
        }) { e in XCTAssertEqual(e as? BaseInstaller.Failure, .cancelled) }
        XCTAssertEqual(installedVersion(), "keep")
        XCTAssertEqual(runLeftovers(), [])
    }

    /// 「取消」 while 正在安装 (the UI still offers it): a cancel that lands before the swap wins and the old
    /// base stays; the swap itself checks under the same lock, so a success is only reported for a real swap.
    func testCancelAtInstallingKeepsOldBase() throws {
        try makeBase(in: store.paths.baseDir, version: "keep")
        let inst = BaseInstaller(store: store)
        XCTAssertThrowsError(try inst.installArchive(try makeArchive(version: "new"), expectedSHA256: nil) { step in
            if case .installing = step { inst.cancel() }
        }) { e in XCTAssertEqual(e as? BaseInstaller.Failure, .cancelled) }
        XCTAssertEqual(installedVersion(), "keep")
        XCTAssertEqual(runLeftovers(), [])
    }

    func testSHA256CheckedBeforeAnythingIsUnpacked() throws {
        let archive = try makeArchive()
        var steps: [BaseInstaller.Step] = []
        XCTAssertThrowsError(try BaseInstaller(store: store).installArchive(archive, expectedSHA256: String(repeating: "b", count: 64)) {
            steps.append($0)
        })
        XCTAssertTrue(steps.contains { if case .hashing = $0 { return true }; return false })
        XCTAssertFalse(steps.contains { if case .extracting = $0 { return true }; return false }, "\(steps)")
        steps = []
        _ = try BaseInstaller(store: store).installArchive(archive, expectedSHA256: Self.hex(try Data(contentsOf: archive))) { steps.append($0) }
        let firstExtract = steps.firstIndex { if case .extracting = $0 { return true }; return false }
        let lastHash = steps.lastIndex { if case .hashing = $0 { return true }; return false }
        XCTAssertNotNil(firstExtract); XCTAssertNotNil(lastHash)
        XCTAssertLessThan(lastHash!, firstExtract!)
    }

    /// zstd / tar only read the bytes that were hashed: the caller's file rewritten in place right after the
    /// up-front check (same inode, as another process could) does not reach the decoder.
    func testDecoderReadsOnlyTheHashedSnapshot() throws {
        let archive = try makeArchive()
        let sha = Self.hex(try Data(contentsOf: archive))
        var rewritten = false
        let release = try BaseInstaller(store: store).installArchive(archive, expectedSHA256: sha) { step in
            guard !rewritten, case .hashing(let f) = step, f >= 1 else { return }
            rewritten = true
            let h = try! FileHandle(forWritingTo: archive)
            try! h.write(contentsOf: Data("not an archive".utf8))
            try! h.truncate(atOffset: 14)
            try! h.close()
        }
        XCTAssertTrue(rewritten, "the hook ran after the whole file was hashed")
        XCTAssertEqual(release.version, "0.1.0")
        XCTAssertEqual(store.baseArchiveSHA256, sha)
        XCTAssertEqual(runLeftovers(), [])
    }

    // MARK: archive snapshots

    func testSnapshotIsPrivateAndLeavesRegularSourceModeAlone() throws {
        let archive = try makeArchive()
        XCTAssertEqual(chmod(archive.path, 0o644), 0)
        let hash = Self.hex(try Data(contentsOf: archive))
        var inspected = false
        _ = try BaseInstaller(store: store).installArchive(archive, expectedSHA256: hash) { [self] step in
            guard step == .hashing(0) else { return }
            inspected = true
            do {
                let staging = try XCTUnwrap(runLeftovers().first)
                let snapshot = store.paths.runDir.appendingPathComponent(staging).appendingPathComponent("archive")
                let source = try fileStat(archive)
                let copy = try fileStat(snapshot)
                XCTAssertEqual(source.st_mode & 0o777, 0o644)
                XCTAssertEqual(copy.st_mode & S_IFMT, S_IFREG)
                XCTAssertEqual(copy.st_mode & 0o777, 0o600)
                XCTAssertEqual(copy.st_nlink, 1)
                XCTAssertNotEqual(copy.st_ino, source.st_ino)
            } catch { XCTFail("\(error)") }
        }
        XCTAssertTrue(inspected)
        XCTAssertEqual(try fileStat(archive).st_mode & 0o777, 0o644)
        XCTAssertEqual(runLeftovers(), [])
    }

    func testSnapshotRejectsSymlinkAndPreservesTargetMode() throws {
        let archive = try makeArchive()
        XCTAssertEqual(chmod(archive.path, 0o644), 0)
        let link = work.appendingPathComponent("selected.tar.zst")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: archive)
        let hash = Self.hex(try Data(contentsOf: archive))
        var steps: [BaseInstaller.Step] = []
        XCTAssertThrowsError(try BaseInstaller(store: store).installArchive(link, expectedSHA256: hash) {
            steps.append($0)
        })
        XCTAssertEqual(try fileStat(archive).st_mode & 0o777, 0o644)
        XCTAssertEqual(try fileStat(link).st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(steps, [])
        XCTAssertEqual(runLeftovers(), [])
    }

    func testCrossVolumeSnapshotCopiesPinnedBytes() throws {
        let archive = try crossVolumeArchive()
        let hash = Self.hex(try Data(contentsOf: archive))
        let release = try install(archive, sha: hash)
        XCTAssertEqual(release.version, "0.1.0")
        XCTAssertEqual(store.baseArchiveSHA256, hash)
        XCTAssertEqual(try fileStat(archive).st_mode & 0o777, 0o644)
        XCTAssertEqual(runLeftovers(), [])
    }

    func testCrossVolumeSnapshotRejectsOversizeInputBeforeCopy() throws {
        let archive = try crossVolumeArchive()
        let inst = BaseInstaller(store: store)
        inst.maxExtractedBytes = try fileStat(archive).st_size - 1
        let preserved = try preserveInstalledFiles()
        var steps: [BaseInstaller.Step] = []
        XCTAssertThrowsError(try inst.installArchive(archive, expectedSHA256: String(repeating: "0", count: 64)) {
            steps.append($0)
        }) { XCTAssertTrue("\($0)".contains("归档文件超过"), "\($0)") }
        XCTAssertEqual(steps, [])
        try preserved()
    }

    func testCrossVolumeSnapshotStopsWhenSourceGrows() throws {
        let archive = try crossVolumeArchive()
        let inst = BaseInstaller(store: store)
        inst.maxExtractedBytes = try fileStat(archive).st_size
        let preserved = try preserveInstalledFiles()
        var steps: [BaseInstaller.Step] = []
        XCTAssertThrowsError(try inst.installArchive(archive, expectedSHA256: String(repeating: "0", count: 64)) { step in
            steps.append(step)
            if step == .copying {
                XCTAssertEqual(truncate(archive.path, inst.maxExtractedBytes + 1), 0)
            }
        }) { XCTAssertTrue("\($0)".contains("归档文件超过"), "\($0)") }
        XCTAssertEqual(steps, [.copying])
        try preserved()
    }

    func testCrossVolumeSnapshotCancellationStopsBeforeHashing() throws {
        let archive = try crossVolumeArchive()
        let inst = BaseInstaller(store: store)
        let preserved = try preserveInstalledFiles()
        var steps: [BaseInstaller.Step] = []
        XCTAssertThrowsError(try inst.installArchive(archive, expectedSHA256: String(repeating: "0", count: 64)) { step in
            steps.append(step)
            if step == .copying { inst.cancel() }
        }) { XCTAssertEqual($0 as? BaseInstaller.Failure, .cancelled) }
        XCTAssertEqual(steps, [.copying])
        try preserved()
    }

    func testCrossVolumeSnapshotPreservesExtractionSpace() throws {
        let archive = try makeArchive(compress: false)
        let image = work.appendingPathComponent("space.sparseimage")
        let mount = work.appendingPathComponent("mount")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
        try diskImage(["create", "-quiet", "-type", "SPARSE", "-size", "3312m", "-fs", "APFS", image.path])
        try diskImage(["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path])
        defer { XCTAssertNoThrow(try diskImage(["detach", "-quiet", mount.path])) }
        XCTAssertNotEqual(try fileStat(mount).st_dev, try fileStat(archive).st_dev)
        let paths = CCHPaths(root: mount.appendingPathComponent("test-home"))
        try DataLayout.prepare(paths.root)
        store = AccountStore(paths: paths)
        let preserved = try preserveInstalledFiles()
        var volume = statfs()
        XCTAssertEqual(statfs(mount.path, &volume), 0)
        let available = Int64(volume.f_bavail) * Int64(volume.f_bsize)
        XCTAssertGreaterThan(available, BaseInstaller.requiredFreeBytes)
        // Make the sparse input just bigger than the measured surplus over the 3 GiB reserve.
        XCTAssertEqual(truncate(archive.path, available - BaseInstaller.requiredFreeBytes + (4 << 20)), 0)
        var hashed = false
        XCTAssertThrowsError(try BaseInstaller(store: store).installArchive(
            archive, expectedSHA256: String(repeating: "0", count: 64)
        ) { step in
            if case .hashing = step { hashed = true }
        }) { XCTAssertTrue("\($0)".contains("磁盘空间不足"), "\($0)") }
        XCTAssertFalse(hashed)
        try preserved()
    }

    private func crossVolumeArchive() throws -> URL {
        guard let mount = ProcessInfo.processInfo.environment["CCH_CASE_SENSITIVE_ROOT"] else {
            throw XCTSkip("Set CCH_CASE_SENSITIVE_ROOT to an isolated APFS mount")
        }
        let archive = URL(fileURLWithPath: mount).appendingPathComponent("snapshot-\(UUID().uuidString).tar")
        try FileManager.default.copyItem(at: makeArchive(compress: false), to: archive)
        addTeardownBlock { try FileManager.default.removeItem(at: archive) }
        XCTAssertNotEqual(try fileStat(archive).st_dev, try fileStat(store.paths.runDir).st_dev)
        XCTAssertEqual(chmod(archive.path, 0o644), 0)
        return archive
    }

    private func fileStat(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return info
    }

    private func diskImage(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
    }

    private func preserveInstalledFiles() throws -> () throws -> Void {
        let paths = store.paths
        try makeBase(in: paths.baseDir, version: "keep", disk: Data("old base".utf8))
        let account = try XCTUnwrap(AccountID("snapshot-fixture"))
        try FileManager.default.createDirectory(at: paths.accountDir(account), withIntermediateDirectories: true)
        let accountFiles = [paths.configFile(account), paths.disk(account), paths.efi(account)]
        for file in accountFiles { try Data(file.lastPathComponent.utf8).write(to: file) }
        let saved = try ([paths.baseDisk, paths.baseEFI, paths.baseManifest] + accountFiles).map {
            ($0, try Data(contentsOf: $0), try fileStat($0))
        }
        return {
            for (file, bytes, info) in saved {
                XCTAssertEqual(try Data(contentsOf: file), bytes)
                XCTAssertEqual(try self.fileStat(file).st_ino, info.st_ino)
                XCTAssertEqual(try self.fileStat(file).st_mode, info.st_mode)
            }
            XCTAssertEqual(self.runLeftovers(), [])
        }
    }

    /// A small zstd file that inflates past the cap is stopped mid-stream, nothing installed.
    func testDecompressionBombStopped() throws {
        let src = work.appendingPathComponent("bomb")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try Data(count: 64 << 20).write(to: src.appendingPathComponent("zeros"))
        let plain = work.appendingPathComponent("bomb.tar")
        try tar(src, members: ["zeros"], to: plain)
        let bomb = work.appendingPathComponent("bomb.tar.zst")
        try Self.zstd(try Data(contentsOf: plain)).write(to: bomb)
        XCTAssertLessThan(try Data(contentsOf: bomb).count, 1 << 20)
        let inst = BaseInstaller(store: store)
        inst.maxExtractedBytes = 8 << 20
        XCTAssertThrowsError(try inst.installArchive(bomb, expectedSHA256: nil) { _ in }) { e in
            XCTAssertTrue("\(e)".contains("上限"), "\(e)")
        }
        XCTAssertFalse(store.baseAvailable)
        XCTAssertEqual(runLeftovers(), [])
        XCTAssertEqual(BaseInstaller.defaultMaxExtractedBytes, 16 << 30)
    }

    /// gzip / xz would be inflated inside tar where the cap cannot see it: refused up front.
    func testGzipArchiveRefused() throws {
        let src = work.appendingPathComponent("gz")
        try makeBase(in: src)
        let gz = work.appendingPathComponent("base.tar.gz")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-czf", gz.path, "-C", src.path, BaseInstaller.diskName, BaseInstaller.efiName, BaseInstaller.manifestName]
        try p.run(); p.waitUntilExit()
        XCTAssertThrowsError(try install(gz)) { e in XCTAssertTrue("\(e)".contains("不支持的运行环境格式"), "\(e)") }
        XCTAssertFalse(store.baseAvailable)
    }

    // MARK: directory

    func testDirectoryImport() throws {
        let dir = work.appendingPathComponent("unpacked")
        try makeBase(in: dir.appendingPathComponent("inner"), version: "dir")
        let release = try BaseInstaller(store: store).installDirectory(dir) { _ in }
        XCTAssertEqual(release.version, "dir")
        XCTAssertEqual(installedVersion(), "dir")
        // The source is copied, never moved.
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("inner/\(BaseInstaller.diskName)").path))
        XCTAssertEqual(runLeftovers(), [])
    }

    func testDirectoryImportRejectsOldBaseBeforeCopying() throws {
        let dir = work.appendingPathComponent("old")
        try makeBase(in: dir, capabilities: [])
        XCTAssertThrowsError(try BaseInstaller(store: store).installDirectory(dir) { _ in }) { e in
            XCTAssertEqual(e as? BaseManifest.ManifestError, .lacksCapabilities(["claude_cache", "display_scale", "netmode_dhcp", "share_bind"]))
        }
        XCTAssertFalse(store.baseAvailable)
    }

    // MARK: sparse disk (issue #1)

    /// Like the official raw: 4 KiB of data at every MiB. APFS zero-fills gaps this small when they are only
    /// skipped (lseek / ftruncate), which is how a 12 GiB raw with ~2 GiB of data ended up 8.93 GiB on disk.
    private static func islandDisk(mib: Int) -> Data {
        var disk = Data(count: mib << 20)
        for i in 0..<mib {
            for j in 0..<4096 { disk[(i << 20) + j] = UInt8(truncatingIfNeeded: (i &* 31) ^ (j &* 2_654_435_761 >> 5) | 1) }
        }
        return disk
    }

    private static func allocatedBytes(_ url: URL) -> Int64 {
        var st = stat()
        return lstat(url.path, &st) == 0 ? Int64(st.st_blocks) * 512 : -1
    }

    /// Turns every all-zero 4 KiB block of `url` into a hole, so bsdtar archives it as GNU sparse (export-release.sh).
    private static func punchZeroBlocks(_ url: URL) throws {
        let fd = open(url.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var st = stat()
        fstat(fd, &st)
        var buf = [UInt8](repeating: 0, count: 4096)
        var off: off_t = 0
        while off < st.st_size {
            let n = pread(fd, &buf, 4096, off)
            if n == 4096, buf.allSatisfy({ $0 == 0 }) {
                var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off, fp_length: 4096)
                XCTAssertEqual(fcntl(fd, F_PUNCHHOLE, &hole), 0)
            }
            off += 4096
        }
    }

    /// The three base files around `disk`, archived the way export-release.sh does (pax; GNU sparse when the
    /// source raw has holes), zstd-compressed.
    private func makeArchive(disk: Data, sparseSource: Bool, version: String = "sparse") throws -> URL {
        let src = work.appendingPathComponent("src-\(UUID().uuidString)")
        try makeBase(in: src, version: version, disk: disk)
        let raw = src.appendingPathComponent(BaseInstaller.diskName)
        if sparseSource { try Self.punchZeroBlocks(raw) }
        let plain = work.appendingPathComponent("base-\(UUID().uuidString).tar")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-c", "--format", "pax", "-f", plain.path, "-C", src.path, BaseInstaller.manifestName, BaseInstaller.diskName, BaseInstaller.efiName]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let tarData = try Data(contentsOf: plain)
        if sparseSource {
            // The fixture really exercises the GNU sparse path: holes are not in the tar stream.
            XCTAssertLessThan(tarData.count, disk.count / 8)
            XCTAssertNotNil(tarData.range(of: Data("GNU.sparse.realsize".utf8)))
        } else {
            XCTAssertGreaterThan(tarData.count, disk.count)
        }
        let out = plain.appendingPathExtension("zst")
        try Self.zstd(tarData).write(to: out)
        return out
    }

    /// Issue #1: an official-style sparse archive must install sparse (data + small overhead), not zero-filled.
    func testSparseArchiveInstallsSparse() throws {
        let disk = Self.islandDisk(mib: 48)
        let archive = try makeArchive(disk: disk, sparseSource: true)
        _ = try install(archive, sha: Self.hex(try Data(contentsOf: archive)))
        let raw = store.paths.baseDisk
        XCTAssertEqual(try Data(contentsOf: raw), disk)
        let allocated = Self.allocatedBytes(raw)
        XCTAssertLessThanOrEqual(allocated, 2 << 20, "48 MiB raw with 192 KiB of data took \(allocated) bytes on disk")
    }

    /// The published archive itself (opt-in: `CCH_OFFICIAL_BASE_ARCHIVE=<path to cchouse-base-*.tar.zst>`,
    /// optional `CCH_OFFICIAL_BASE_SHA256`): installs, verifies and stays within 3 GiB on disk.
    func testOfficialArchiveInstallsSparse() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CCH_OFFICIAL_BASE_ARCHIVE"], !path.isEmpty else { throw XCTSkip("CCH_OFFICIAL_BASE_ARCHIVE not set") }
        let release = try install(URL(fileURLWithPath: path), sha: env["CCH_OFFICIAL_BASE_SHA256"])
        let raw = store.paths.baseDisk
        let size = (try FileManager.default.attributesOfItem(atPath: raw.path)[.size] as? NSNumber)?.uint64Value
        XCTAssertEqual(size, release.diskSize)
        let allocated = Self.allocatedBytes(raw)
        print("official base: logical \(release.diskSize) bytes, allocated \(allocated) bytes")
        XCTAssertLessThanOrEqual(allocated, 3 << 30)
    }

    func testOfficialInstalledCloneAcceptsLegacyManifestAndRejectsChangedEFI() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CCH_OFFICIAL_BASE_ARCHIVE"], !path.isEmpty,
              let pin = env["CCH_OFFICIAL_BASE_SHA256"].flatMap(BaseManifest.normalizeSHA256) else {
            throw XCTSkip("CCH_OFFICIAL_BASE_ARCHIVE and CCH_OFFICIAL_BASE_SHA256 are required")
        }
        let release = try install(URL(fileURLWithPath: path), sha: pin)
        try FileManager.default.removeItem(at: installedManifestFingerprint)
        XCTAssertEqual(store.baseArchiveSHA256, pin)
        let installer = BaseInstaller(store: store)
        let clone = try installer.snapshotInstalledClone()
        let verified = try await installer.verifyInstalledClone(clone)
        XCTAssertEqual(verified, release)
        try changeFirstByte(of: store.paths.baseEFI)
        let mismatched = try installer.snapshotInstalledClone()
        XCTAssertEqual(store.baseArchiveSHA256, pin)
        await assertCloneRejected(mismatched, by: installer, containing: "EFI 校验失败")
    }

    /// Zero blocks inside the tar stream (a dense, non-sparse archive) become holes as well.
    func testDenseArchiveZeroBlocksBecomeHoles() throws {
        let disk = Self.islandDisk(mib: 48)
        _ = try install(try makeArchive(disk: disk, sparseSource: false))
        let raw = store.paths.baseDisk
        XCTAssertEqual(try Data(contentsOf: raw), disk)
        let allocated = Self.allocatedBytes(raw)
        XCTAssertLessThanOrEqual(allocated, 2 << 20, "48 MiB raw with 192 KiB of data took \(allocated) bytes on disk")
    }

    /// The 16 GiB cap counts what a sparse member expands to, not only the (small) tar stream.
    func testSparseLogicalSizeCountsAgainstCap() throws {
        let archive = try makeArchive(disk: Self.islandDisk(mib: 48), sparseSource: true)
        let inst = BaseInstaller(store: store)
        inst.maxExtractedBytes = 16 << 20
        XCTAssertThrowsError(try inst.installArchive(archive, expectedSHA256: nil) { _ in }) { e in
            XCTAssertTrue("\(e)".contains("上限"), "\(e)")
        }
        XCTAssertFalse(store.baseAvailable)
        XCTAssertEqual(runLeftovers(), [])
    }

    /// Only the three base files are ever written, at fixed names: `..` paths and links are refused, nothing
    /// lands outside the staging directory.
    func testHostileMembersRefused() throws {
        let src = work.appendingPathComponent("hostile-\(UUID().uuidString)")
        try makeBase(in: src)
        let escape = work.appendingPathComponent("escaped.txt")
        func archive(_ args: [String]) throws -> URL {
            let out = work.appendingPathComponent("h-\(UUID().uuidString).tar")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            p.arguments = ["-c", "--format", "pax", "-f", out.path, "-C", src.path] + args
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
            return out
        }
        try Data("x".utf8).write(to: src.appendingPathComponent("escaped.txt"))
        let dotdot = try archive(["-s", ",^escaped.txt$,../escaped.txt,", "escaped.txt",
                                  BaseInstaller.manifestName, BaseInstaller.diskName, BaseInstaller.efiName])
        XCTAssertThrowsError(try install(dotdot))
        XCTAssertFalse(FileManager.default.fileExists(atPath: escape.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.runDir.deletingLastPathComponent().appendingPathComponent("escaped.txt").path))

        let linkDir = work.appendingPathComponent("link-\(UUID().uuidString)")
        try makeBase(in: linkDir)
        try FileManager.default.removeItem(at: linkDir.appendingPathComponent(BaseInstaller.efiName))
        try FileManager.default.createSymbolicLink(atPath: linkDir.appendingPathComponent(BaseInstaller.efiName).path,
                                                   withDestinationPath: "/etc/hosts")
        let linked = work.appendingPathComponent("link.tar")
        try tar(linkDir, members: [BaseInstaller.manifestName, BaseInstaller.diskName, BaseInstaller.efiName], to: linked)
        XCTAssertThrowsError(try install(linked))
        XCTAssertFalse(store.baseAvailable)
        XCTAssertEqual(runLeftovers(), [])
    }

    func testCleanLeftovers() throws {
        let run = store.paths.runDir
        for n in ["base-staging-x", "base-download-y.part", "control.sock"] {
            try Data().write(to: run.appendingPathComponent(n))
        }
        BaseInstaller.cleanLeftovers(runDir: run)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: run.path), ["control.sock"])
    }
}

final class CLIInstallerTests: XCTestCase {
    private var dir: URL!
    private var bundled: String!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-cli-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("cchouse.app/Contents/Resources/bin")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        bundled = app.appendingPathComponent("cch").path
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: bundled))
        chmod(bundled, 0o755)
    }

    override func tearDownWithError() throws {
        chmod(dir.appendingPathComponent("sys").path, 0o755)
        try? FileManager.default.removeItem(at: dir)
    }

    private func installer(sysWritable: Bool) throws -> CLIInstaller {
        let sys = dir.appendingPathComponent("sys")
        try FileManager.default.createDirectory(at: sys, withIntermediateDirectories: true)
        chmod(sys.path, sysWritable ? 0o755 : 0o555)
        return CLIInstaller(bundled: bundled, links: [sys.appendingPathComponent("cch").path, dir.appendingPathComponent("user/bin/cch").path])
    }

    func testPrefersFirstWritableDirAndUninstalls() throws {
        let inst = try installer(sysWritable: true)
        XCTAssertEqual(inst.status, .notInstalled)
        let at = try inst.install()
        XCTAssertEqual(at, inst.links[0])
        XCTAssertEqual(inst.status, .installed(inst.links[0]))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: at), bundled)
        XCTAssertEqual(inst.uninstall(), [])
        XCTAssertEqual(inst.status, .notInstalled)
    }

    func testFallsBackToUserDirWhenSystemDirReadOnly() throws {
        let inst = try installer(sysWritable: false)
        let at = try inst.install()
        XCTAssertEqual(at, inst.links[1])
        XCTAssertEqual(inst.status, .installed(inst.links[1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inst.links[0]))
    }

    func testStaleLinkFromOtherCchouseCopyRepaired() throws {
        let inst = try installer(sysWritable: true)
        // A dangling link left by a moved / deleted cchouse.app, and one from the old cli/scripts/install.sh dev build.
        XCTAssertEqual(symlink("/Volumes/Gone/cchouse.app/Contents/Resources/bin/cch", inst.links[0]), 0)
        XCTAssertEqual(CLIInstaller.classify(inst.links[0], bundled: bundled), .stale)
        XCTAssertEqual(inst.status, .stale(inst.links[0]))
        XCTAssertEqual(try inst.install(), inst.links[0])
        XCTAssertEqual(inst.status, .installed(inst.links[0]))
        XCTAssertTrue(CLIInstaller.isCchouseBinary("/Users/example/src/cchouse/cli/.build/arm64-apple-macosx/release/cch"))
        XCTAssertTrue(CLIInstaller.isCchouseBinary("/Applications/cchouse 2.app/Contents/Resources/bin/cch"))
        XCTAssertFalse(CLIInstaller.isCchouseBinary("/opt/homebrew/bin/cch"))
        XCTAssertFalse(CLIInstaller.isCchouseBinary("/Applications/Other.app/Contents/Resources/bin/cch"))
    }

    /// A regular `cch` at the preferred path: refused with a clear error, file kept, nothing installed anywhere.
    func testRegularFileConflictIsNeverOverwritten() throws {
        let inst = try installer(sysWritable: true)
        try Data("#!/bin/sh\necho other\n".utf8).write(to: URL(fileURLWithPath: inst.links[0]))
        XCTAssertEqual(inst.status, .foreign(inst.links[0]))
        XCTAssertThrowsError(try inst.install()) { e in
            XCTAssertTrue("\(e)".contains("无法安装：\(inst.links[0]) 已存在一个不属于 cchouse 的文件"), "\(e)")
            XCTAssertTrue("\(e)".contains("已保留原文件"), "\(e)")
        }
        XCTAssertEqual(try String(contentsOfFile: inst.links[0]), "#!/bin/sh\necho other\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: inst.links[1]))
        XCTAssertEqual(inst.uninstall(), [])
        XCTAssertEqual(try String(contentsOfFile: inst.links[0]), "#!/bin/sh\necho other\n")
    }

    /// Symlinks to another program (live or dangling) at either path are conflicts too.
    func testForeignSymlinkConflictIsNeverOverwritten() throws {
        for target in ["/bin/ls", "/opt/elsewhere/bin/cch"] {
            let inst = try installer(sysWritable: true)
            let userDir = (inst.links[1] as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: userDir, withIntermediateDirectories: true)
            unlink(inst.links[1])
            XCTAssertEqual(symlink(target, inst.links[1]), 0)
            XCTAssertEqual(CLIInstaller.classify(inst.links[1], bundled: bundled), .foreign)
            XCTAssertThrowsError(try inst.install()) { e in
                XCTAssertTrue("\(e)".contains("指向其他程序的符号链接"), "\(e)")
            }
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: inst.links[1]), target)
            XCTAssertFalse(FileManager.default.fileExists(atPath: inst.links[0]))
            XCTAssertEqual(inst.uninstall(), [])
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: inst.links[1]), target)
            XCTAssertNotNil(CLIInstaller.conflict(in: inst.links, bundled: bundled))
        }
    }

    func testUnavailableOutsideBundleAndPathHint() {
        XCTAssertEqual(CLIInstaller(bundled: nil, links: ["/tmp/x"]).status, .unavailable)
        XCTAssertNotNil(CLIInstaller.pathHint(for: CLIInstaller.userLink))
        XCTAssertNil(CLIInstaller.pathHint(for: CLIInstaller.systemLink))
        XCTAssertEqual(CLIInstaller.shellQuote("a'b"), #"'a'\''b'"#)
    }
}

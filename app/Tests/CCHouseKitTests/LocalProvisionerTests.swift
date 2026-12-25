import CCHCore
import CryptoKit
import Darwin
import Foundation
import Virtualization
import XCTest
@testable import CCHouseKit

final class LocalProvisionerTests: XCTestCase {
    private func fixture() throws -> URL {
        var template = Array("/tmp/cch-p1a-test.XXXXXX".utf8CString)
        let path = try XCTUnwrap(template.withUnsafeMutableBufferPointer { buf -> String? in
            guard let base = buf.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        })
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private var appDirectory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    func testBundledManifestAndPackageIndex() throws {
        let resources = appDirectory.appendingPathComponent("Resources")
        let bytes = try Data(contentsOf: resources.appendingPathComponent("runtime-manifest.json"))
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: bytes)
        try manifest.validate()
        let packages = try Data(contentsOf: resources.appendingPathComponent(manifest.packagesIndex.resource))
        XCTAssertEqual(digest(packages), manifest.packagesIndex.sha256)
        XCTAssertEqual(manifest.mirrors.snapshot.maxConcurrency, 2)
        let primary = try XCTUnwrap(manifest.mirrors.debianCloud.first)
        XCTAssertEqual(primary.baseURL.host, "mirrors.nju.edu.cn")
        XCTAssertEqual(primary.allowedHosts, ["mirrors.nju.edu.cn"])
        let fallbacks = manifest.mirrors.debianCloud.dropFirst()
        XCTAssertEqual(fallbacks.map { $0.baseURL.host }, ["cloud.debian.org", "laotzu.ftp.acc.umu.se"])
        let cloud = try XCTUnwrap(fallbacks.first { $0.baseURL.host == "cloud.debian.org" })
        let direct = try XCTUnwrap(fallbacks.first { $0.baseURL.host == "laotzu.ftp.acc.umu.se" })
        XCTAssertTrue(cloud.allowedHosts.contains("laotzu.ftp.acc.umu.se"))
        XCTAssertEqual(direct.baseURL.path, cloud.baseURL.path)
        XCTAssertTrue(Set(manifest.debPackages.map(\.name)).isSuperset(of: [
            "ibus", "ibus-gtk3", "gir1.2-ibus-1.0", "python3-gi", "dbus",
        ]))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        // Match generate-manifest.py: sort object keys and omit insignificant whitespace.
        let keys = ["manifest_version", "debian_image", "packages_index", "deb_packages"]
        let inputs = try Dictionary(uniqueKeysWithValues: keys.map { ($0, try XCTUnwrap(fields[$0])) })
        let canonical = try JSONSerialization.data(withJSONObject: inputs, options: [.sortedKeys, .withoutEscapingSlashes])
        XCTAssertEqual(digest(canonical), manifest.diskID, "Recompute disk_id using generate-manifest.py's canonical JSON formula.")
        XCTAssertTrue(AccountUpgrade.supports(manifest), "The bundled recipe must support existing account upgrades.")
        XCTAssertEqual(manifest.diskID, "d7d1fd718847538db8720e9dd029fd47b54961b349f83d7e8500d6806afdf80e")
        XCTAssertEqual(manifest.debianImage.build, "20261217-2695")
        let versions = Dictionary(uniqueKeysWithValues: manifest.debPackages.map { ($0.name, $0.version) })
        XCTAssertEqual(versions["sudo"], "1.9.16p2-3+deb13u9")
        XCTAssertEqual(versions["dbus-user-session"], "1.16.6-0+deb13u1")
        XCTAssertEqual(versions["libheif1"], "1.23.7-2~deb13u1")
        XCTAssertEqual(versions["libde265-0"], "1.1.3-0+deb13u1")
        let preceding = BaseManifest(version: "13.20261221.1", diskID: "ce0c2ad221ee120f23f0e4724d2acf943a8a060c97456d43e8d63fbb2fe06c0c",
                                    diskSHA256: manifest.debianImage.sha256, diskSize: 12 << 30,
                                    efiSHA256: manifest.debianImage.sha256)
        XCTAssertTrue(RuntimeFreshness.canAutoUpgrade(installed: preceding, to: manifest))
        XCTAssertTrue(AccountStore.shouldExpandFreshClone(preceding))
        let previous = BaseManifest(version: "13.20261221.1", diskID: "05a029e7e12c55b6b8fb55da68fdd43c817ac1b857d1f4e4af3a8759ea4dfcb2",
                                    diskSHA256: manifest.debianImage.sha256, diskSize: 12 << 30,
                                    efiSHA256: manifest.debianImage.sha256)
        XCTAssertTrue(RuntimeFreshness.canAutoUpgrade(installed: previous, to: manifest))
        XCTAssertTrue(AccountStore.shouldExpandFreshClone(previous))
        let current = BaseManifest(version: manifest.manifestVersion, diskID: manifest.diskID,
                                   diskSHA256: manifest.debianImage.sha256, diskSize: 12 << 30,
                                   efiSHA256: manifest.debianImage.sha256)
        XCTAssertTrue(AccountStore.shouldExpandFreshClone(current))
        XCTAssertTrue(
            manifest.supersedesDiskIDs?.contains("f29b3106e70b60f1b02d6365f69be269e91f2266d3f40ecaf64503fdd97e3943") == true,
            "supersedes_disk_ids must include the previous v0.1.35 disk_id"
        )
        XCTAssertTrue(
            manifest.supersedesDiskIDs?.contains("b888483b5cc4f9892a2f882e149191e74cc921a5b9e9d21a4929c1ce2495106f") == true,
            "supersedes_disk_ids must include the previous 13.20261215.1 disk_id"
        )
    }

    func testBundledManifestVersionLocksGuestFilesRecipe() throws {
        let pinnedManifestVersion = "13.20261226.1"
        let pinnedRecipeDigest = "88314510785a464eca5ed6bcd32fb30071e8020a76210dab995515c1e2594922"
        let updateInstructions = "When guest-image/files/ changes, bump manifest_version in "
            + "app/Resources/runtime-manifest.json, recompute disk_id, and update the pinned version and recipe digest in this test."
        let manifestURL = appDirectory.appendingPathComponent("Resources/runtime-manifest.json")
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: manifestURL))

        // build-app.sh copies this tree into guest-files for the seed and also ships
        // cch-ime-session as a guest script. The compiled guest binaries are separate inputs.
        let files = appDirectory.deletingLastPathComponent().appendingPathComponent("guest-image/files")
        let manager = FileManager.default
        var enumerationError: Error?
        let entries = try XCTUnwrap(manager.enumerator(at: files, includingPropertiesForKeys: nil, errorHandler: { _, error in
            enumerationError = error
            return false
        }))
        var records: [(path: String, contentDigest: String, mode: Int)] = []
        for case let file as URL in entries where file.lastPathComponent != ".DS_Store" {
            let attributes = try manager.attributesOfItem(atPath: file.path)
            let type = attributes[.type] as? FileAttributeType
            if type == .typeDirectory { continue }
            let path = String(file.path.dropFirst(files.path.count + 1))
            guard type == .typeRegular else { return XCTFail("Expected a regular guest recipe file at \(path)") }
            let mode = try XCTUnwrap(attributes[.posixPermissions] as? Int)
            records.append((path, digest(try Data(contentsOf: file)), mode))
        }
        if let enumerationError { throw enumerationError }
        records.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        // Encode each record as NUL-delimited path, lowercase SHA-256, and octal mode.
        let recipe = records.map {
            "\($0.path)\0\($0.contentDigest)\0\(String(format: "%04o", $0.mode))\0"
        }.joined()
        XCTAssertEqual(manifest.manifestVersion, pinnedManifestVersion, updateInstructions)
        XCTAssertEqual(digest(Data(recipe.utf8)), pinnedRecipeDigest, updateInstructions)
    }

    func testOfflineVMAllowsOnlyExpectedDevices() throws {
        let dir = try fixture()
        let disk = dir.appendingPathComponent("disk.raw")
        let seed = dir.appendingPathComponent("seed.iso")
        let repo = dir.appendingPathComponent("cchdeb", isDirectory: true)
        try Data(count: 4096).write(to: disk)
        try Data(count: 4096).write(to: seed)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
        let pipe = Pipe()
        func config() throws -> VZVirtualMachineConfiguration {
            try ProvisioningVM.configuration(disk: disk, seed: seed, repository: repo,
                                             bootFiles: .init(partitionID: UUID(), kernel: disk, initrd: disk),
                                             output: pipe.fileHandleForWriting)
        }
        try ProvisioningVM.assertOfflineIsolation(config())
        let mutations: [(VZVirtualMachineConfiguration) -> Void] = [
            { $0.networkDevices = [VZVirtioNetworkDeviceConfiguration()] },
            { $0.socketDevices = [VZVirtioSocketDeviceConfiguration()] },
            { $0.consoleDevices = [VZVirtioConsoleDeviceConfiguration()] },
            { $0.serialPorts = [] },
            { $0.storageDevices.reverse() },
            {
                let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
                serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: pipe.fileHandleForReading,
                                                                      fileHandleForWriting: pipe.fileHandleForWriting)
                $0.serialPorts = [serial]
            },
            {
                let fs = VZVirtioFileSystemDeviceConfiguration(tag: "cchdeb")
                fs.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: repo, readOnly: false))
                $0.directorySharingDevices = [fs]
            },
            {
                let fs = VZVirtioFileSystemDeviceConfiguration(tag: "cchdeb")
                fs.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: dir, readOnly: true))
                $0.directorySharingDevices = [fs]
            },
        ]
        for mutate in mutations {
            let unsafe = try config()
            mutate(unsafe)
            XCTAssertThrowsError(try ProvisioningVM.assertOfflineIsolation(unsafe))
        }
    }

    func testSerialSuccessRequiresThreeSignalsAndOrderedCompleteMarkers() {
        for marker in [false, true] {
            for code: Int32? in [nil, 0, 100] {
                for clean in [false, true] {
                    var serial = ProvisioningSerialEvents()
                    if marker { _ = serial.consume("CCH-PROVISIONED\r") }
                    if let code { _ = serial.consume("CCH-SCRIPT-EXIT \(code)\r") }
                    XCTAssertEqual(serial.result(didShutDownCleanly: clean).succeeded, marker && code == 0 && clean)
                }
            }
        }
        for lines in [
            ["prefix CCH-PROVISIONED", "CCH-SCRIPT-EXIT 0"],
            ["CCH-SCRIPT-EXIT 0", "CCH-PROVISIONED"],
            ["CCH-PROVISIONED", "CCH-SCRIPT-EXIT 100", "CCH-SCRIPT-EXIT 0"],
            ["CCH-PROVISION-FAILED", "CCH-PROVISIONED", "CCH-SCRIPT-EXIT 0"],
        ] {
            var serial = ProvisioningSerialEvents()
            for line in lines { _ = serial.consume(line) }
            XCTAssertFalse(serial.result(didShutDownCleanly: true).succeeded)
        }
    }

    func testSingleRegularArchiveExpandsToSparseTarget() async throws {
        let dir = try fixture()
        let archive = dir.appendingPathComponent("fixture.tar")
        let expected = Data("raw".utf8)
        try writeTar([("disk.raw", "0", "", expected)], to: archive)
        let disk = try await LocalProvisioner.extractImage(archive, in: dir)
        XCTAssertEqual(try ProvisioningMedia.fingerprint(disk).size, LocalProvisioner.targetDiskSize)
        let handle = try FileHandle(forReadingFrom: disk)
        defer { try? handle.close() }
        XCTAssertEqual(try handle.read(upToCount: expected.count), expected)
    }

    func testTarRefusesLinksTraversalAbsolutePathsAndExtraMembers() async throws {
        let payload = Data("raw".utf8)
        for entries: [(String, Character, String, Data)] in [
            [("disk.raw", "2", "/elsewhere", Data())],
            [("disk.raw", "1", "other", Data())],
            [("../disk.raw", "0", "", payload)],
            [("/disk.raw", "0", "", payload)],
            [("some disk.raw", "0", "", payload)],
            [("disk.raw", "0", "", payload), ("extra", "0", "", payload)],
        ] {
            let dir = try fixture()
            let archive = dir.appendingPathComponent("fixture.tar")
            try writeTar(entries, to: archive)
            do {
                _ = try await LocalProvisioner.extractImage(archive, in: dir)
                XCTFail("Accepted invalid archive \(entries.map { $0.0 })")
            } catch {
                XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("disk.raw").path))
            }
        }
    }

    func testArchiveListingRefusesDiskThatWouldNeedToShrink() {
        let oversized = LocalProvisioner.targetDiskSize + 1
        XCTAssertThrowsError(try LocalProvisioner.validateArchiveListing("-rw-------  0 0  0 \(oversized) Dec 4 14:00 disk.raw\n"))
    }

    private func writeTar(_ entries: [(String, Character, String, Data)], to archive: URL) throws {
        var archiveData = Data()
        for (name, type, link, contents) in entries {
            var header = Data(count: 512)
            func put(_ text: String, at offset: Int) {
                header.replaceSubrange(offset..<(offset + text.utf8.count), with: text.utf8)
            }
            put(name, at: 0)
            put("0000600", at: 100)
            put("0000000", at: 108)
            put("0000000", at: 116)
            put(String(format: "%011o", contents.count), at: 124)
            put("00000000000", at: 136)
            put("        ", at: 148)
            put(String(type), at: 156)
            put(link, at: 157)
            put("ustar\0" + "00", at: 257)
            put(String(format: "%06o", header.reduce(0) { $0 + Int($1) }) + "\0 ", at: 148)
            archiveData.append(header)
            archiveData.append(contents)
            archiveData.append(Data(count: (512 - contents.count % 512) % 512))
        }
        archiveData.append(Data(count: 1024))
        try archiveData.write(to: archive)
    }

    func testCommitFirstInstallAndAtomicSwap() throws {
        let root = try fixture()
        let paths = CCHPaths(root: root)
        try DataLayout.prepare(root)
        try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        let first = try staging(paths, disk: "first", efi: "old")
        try store.commitBaseStaging(first, expectedDiskID: diskID) { false }
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(try String(contentsOf: paths.baseDisk, encoding: .utf8), "first")

        let second = try staging(paths, disk: "second", efi: "new")
        try store.commitBaseStaging(second, expectedDiskID: diskID) { false }
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertEqual(try String(contentsOf: paths.baseDisk, encoding: .utf8), "second")
        XCTAssertEqual(try String(contentsOf: paths.baseEFI, encoding: .utf8), "new")
    }

    func testCommitRejectsTamperMismatchedEFIWrongIDAndCancellation() throws {
        let paths = CCHPaths(root: try fixture())
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let initial = try staging(paths, disk: "old", efi: "efi")
        try store.commitBaseStaging(initial, expectedDiskID: diskID) { false }
        let current = try staging(paths, disk: "raw", efi: "new")
        let raw = current.appendingPathComponent(BaseManifest.diskName), efi = current.appendingPathComponent(BaseManifest.efiName)
        try Data("bad".utf8).write(to: raw)
        XCTAssertThrowsError(try store.commitBaseStaging(current, expectedDiskID: diskID) { false })
        try Data("raw".utf8).write(to: raw)
        try Data("bad".utf8).write(to: efi)
        XCTAssertThrowsError(try store.commitBaseStaging(current, expectedDiskID: diskID) { false })
        try Data("new".utf8).write(to: efi)
        XCTAssertThrowsError(try store.commitBaseStaging(current, expectedDiskID: String(repeating: "b", count: 64)) { false })
        try FileManager.default.removeItem(at: efi)
        try FileManager.default.createSymbolicLink(at: efi, withDestinationURL: paths.baseEFI)
        XCTAssertThrowsError(try store.commitBaseStaging(current, expectedDiskID: diskID) { false })
        try FileManager.default.removeItem(at: efi)
        try Data("new".utf8).write(to: efi)

        // Cancellation has another opportunity after both hashes and before any rename.
        XCTAssertThrowsError(try store.commitBaseStaging(current, expectedDiskID: diskID) {
            guard store.baseLock.try() else { return true }
            store.baseLock.unlock()
            return false
        }) { XCTAssertTrue($0 is CancellationError) }
        // A same-size in-place write after hashing must still invalidate the candidate.
        XCTAssertThrowsError(try store.commitBaseStaging(current, expectedDiskID: diskID) {
            if store.baseLock.try() {
                store.baseLock.unlock()
            } else {
                try? Data("bad".utf8).write(to: raw)
            }
            return false
        })
        XCTAssertEqual(try String(contentsOf: paths.baseDisk, encoding: .utf8), "old")
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
        try FileManager.default.removeItem(at: current)
    }

    func testLocalBaseCloneRejectsSameSizeMutationAfterCommitAndRelaunch() throws {
        let paths = CCHPaths(root: try fixture())
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        try store.commitBaseStaging(staging(paths, disk: "raw", efi: "efi"), expectedDiskID: diskID) { false }
        let rebooted = AccountStore(paths: paths, secrets: MemorySecretStore())
        let valid = try XCTUnwrap(AccountID("valid"))
        _ = try rebooted.create(id: valid, displayName: "Valid", network: .offline,
                                node: nil, secret: nil, probe: nil)
        XCTAssertEqual(try Data(contentsOf: paths.disk(valid)), Data("raw".utf8))
        try Data("bad".utf8).write(to: paths.baseDisk)
        let bad = try XCTUnwrap(AccountID("bad"))
        XCTAssertThrowsError(try rebooted.create(id: bad, displayName: "Bad", network: .offline,
                                                node: nil, secret: nil, probe: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.accountDir(bad).path))
    }

    private var diskID: String { String(repeating: "a", count: 64) }

    private func staging(_ paths: CCHPaths, disk: String, efi: String) throws -> URL {
        let directory = paths.baseStagingDir(UUID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let raw = Data(disk.utf8), nvram = Data(efi.utf8)
        try raw.write(to: directory.appendingPathComponent(BaseManifest.diskName))
        try nvram.write(to: directory.appendingPathComponent(BaseManifest.efiName))
        let manifest: [String: Any] = [
            "version": "fixture",
            "built_at": "2026-12-04T00:00:00Z",
            "disk_id": diskID,
            "disk": ["sha256": digest(raw), "size_bytes": raw.count],
            "efi": ["sha256": digest(nvram)],
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: directory.appendingPathComponent(BaseManifest.manifestName))
        return directory
    }

    func testGPTAndExt4ExtractMatchingKernelAndInitrd() throws {
        let dir = try fixture()
        let raw = dir.appendingPathComponent("disk.raw")
        let boot = dir.appendingPathComponent("boot", isDirectory: true)
        try FileManager.default.createDirectory(at: boot, withIntermediateDirectories: false)
        var image = bootFixture()
        try image.write(to: raw)
        let files = try LinuxBootFiles.extract(from: raw, to: boot)
        XCTAssertEqual(files.partitionID.uuidString, "89C9D3F4-8305-4EB5-9639-E73BF7363F55")
        XCTAssertEqual(try Data(contentsOf: files.kernel), Data("Linux".utf8))
        XCTAssertEqual(try Data(contentsOf: files.initrd), Data("initrd".utf8))

        image[512 + 16] ^= 0xff // invalid GPT header CRC
        try image.write(to: raw)
        XCTAssertThrowsError(try LinuxBootFiles.extract(from: raw, to: dir))

        image = bootFixture()
        image[64 * 512 + 5 * 1024 + 3 * 128 + 60] = 100 // kernel extent points outside filesystem
        try image.write(to: raw)
        XCTAssertThrowsError(try LinuxBootFiles.extract(from: raw, to: dir))
    }

    private func bootFixture() -> Data {
        // 512-byte GPT sectors, then a 16-block extent-based ext4 filesystem with 128-byte inodes.
        var disk = Data(count: 128 * 512)
        func bytes(_ value: [UInt8], _ offset: Int) { disk.replaceSubrange(offset..<(offset + value.count), with: value) }
        func num(_ value: some FixedWidthInteger, _ offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { bytes(Array($0), offset) }
        }
        func crc32(_ data: Data) -> UInt32 {
            ~data.reduce(UInt32.max) { crc, byte in
                (0..<8).reduce(crc ^ UInt32(byte)) { value, _ in
                    (value >> 1) ^ (value & 1 == 0 ? 0 : 0xedb88320)
                }
            }
        }
        let h = 512, t = 1024
        bytes(Array("EFI PART".utf8), h)
        num(UInt32(0x10000), h+8)
        num(UInt32(92), h+12)
        num(UInt64(1), h+24)
        num(UInt64(127), h+32)
        num(UInt64(34), h+40)
        num(UInt64(120), h+48)
        num(UInt64(2), h+72)
        num(UInt32(1), h+80)
        num(UInt32(128), h+84)
        bytes([0x45, 0xb0, 0x21, 0xb9, 0xf0, 0x1d, 0xc3, 0x41, 0xaf, 0x44, 0x4c, 0x6f, 0x28, 0x0d, 0x3f, 0xae], t)
        bytes([0xf4, 0xd3, 0xc9, 0x89, 0x05, 0x83, 0xb5, 0x4e, 0x96, 0x39, 0xe7, 0x3b, 0xf7, 0x36, 0x3f, 0x55], t+16)
        num(UInt64(64), t+32)
        num(UInt64(95), t+40)
        num(crc32(disk.subdata(in: t..<(t+128))), h+88)
        num(crc32(disk.subdata(in: h..<(h+92))), h+16)

        let start = 64 * 512, sb = start + 1024
        num(UInt32(16), sb)
        num(UInt32(16), sb+4)
        num(UInt32(16), sb+40)
        num(UInt16(0xef53), sb+56)
        num(UInt16(128), sb+88)
        num(UInt32(0x42), sb+96)
        num(UInt32(5), start+2048+8)
        func inode(_ number: Int, block: UInt32, kind: UInt16, size: UInt32) {
            let i = start + 5 * 1024 + (number - 1) * 128
            num(kind, i)
            num(size, i+4)
            num(UInt32(0x80000), i+32)
            num(UInt16(0xf30a), i+40)
            num(UInt16(1), i+42)
            num(UInt16(4), i+44)
            num(UInt16(1), i+56)
            num(block, i+60)
        }
        inode(2, block: 7, kind: 0x4000, size: 1024)
        inode(3, block: 8, kind: 0x4000, size: 1024)
        inode(4, block: 9, kind: 0x8000, size: 5)
        inode(5, block: 10, kind: 0x8000, size: 6)
        func entry(_ offset: Int, _ number: UInt32, _ length: UInt16, _ name: String) {
            num(number, offset)
            num(length, offset+4)
            bytes([UInt8(name.utf8.count)], offset+6)
            bytes(Array(name.utf8), offset+8)
        }
        entry(start + 7 * 1024, 3, 1024, "boot")
        entry(start + 8 * 1024, 4, 20, "vmlinuz-one")
        entry(start + 8 * 1024 + 20, 5, 1004, "initrd.img-one")
        bytes(Array("Linux".utf8), start + 9 * 1024)
        bytes(Array("initrd".utf8), start + 10 * 1024)
        return disk
    }
}

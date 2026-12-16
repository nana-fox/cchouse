@testable import CCHCore
import Darwin
import Foundation
import XCTest

final class RelayPresetStoreTests: XCTestCase {
    private var root: URL!
    private var paths: CCHPaths!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-relay-presets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = CCHPaths(root: root)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func fileMode(_ url: URL) -> mode_t {
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0, "expected entry at \(url.path)")
        return st.st_mode & 0o7777
    }

    func testSaveLoadRenameDeleteRoundTripAndRedaction() throws {
        let store = RelayPresetStore(paths: paths, kind: .file)
        let secretUUID = "9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d"
        let secretPass = "S3cr3tRelayPass!99"
        let vlessURI = "vless://\(secretUUID)@relay-jp.example.com:443?security=reality&pbk=SecretPubKey123#MySecretFragment"
        let ssUserInfo = Data("aes-256-gcm:\(secretPass)".utf8).base64EncodedString()
        let ssURI = "ss://\(ssUserInfo)@198.51.100.20:8388#Tag"
        let t1 = Date(timeIntervalSince1970: 1_760_000_000)
        let t2 = Date(timeIntervalSince1970: 1_760_000_100)

        let first = try store.save(name: "  东京中转  ", uri: "  \(vlessURI)\n", at: t1)
        let second = try store.save(name: "备用中转", uri: ssURI, at: t2)

        XCTAssertEqual(first.name, "东京中转")
        XCTAssertEqual(first.proto, "vless")
        XCTAssertEqual(first.protoLabel, "VLESS")
        XCTAssertEqual(first.endpointLabel, "relay-jp.example.com:443")
        XCTAssertEqual(first.pickerLabel, "东京中转 · relay-jp.example.com:443")
        XCTAssertFalse(first.endpointLabel.contains(secretUUID))
        XCTAssertFalse(first.pickerLabel.contains("SecretPubKey123"))

        XCTAssertEqual(second.proto, "ss")
        XCTAssertEqual(second.protoLabel, "Shadowsocks")
        XCTAssertEqual(second.endpointLabel, "198.51.100.20:8388")
        XCTAssertFalse(second.endpointLabel.contains(secretPass))

        // Reload from disk via a fresh store instance (newest-first ordering).
        let reloaded = RelayPresetStore(paths: paths, kind: .file)
        XCTAssertEqual(reloaded.listSummaries().map(\.id), [second.id, first.id])
        XCTAssertEqual(try reloaded.uri(for: first.id), vlessURI)
        XCTAssertEqual(try reloaded.uri(for: second.id), ssURI)

        // RelayPreset.description and debugDescription never leak credentials.
        let presets = try reloaded.loadPresets()
        for preset in presets {
            XCTAssertFalse(preset.description.contains(secretUUID))
            XCTAssertFalse(preset.description.contains(secretPass))
            XCTAssertFalse(preset.debugDescription.contains(secretUUID))
            XCTAssertFalse(preset.debugDescription.contains(secretPass))
        }

        // Rename persists.
        let renamed = try reloaded.rename(id: first.id, to: "日本高速中转")
        XCTAssertEqual(renamed.name, "日本高速中转")
        XCTAssertEqual(RelayPresetStore(paths: paths, kind: .file).listSummaries().last?.name, "日本高速中转")

        // Delete persists.
        XCTAssertTrue(try reloaded.delete(id: first.id))
        XCTAssertFalse(try reloaded.delete(id: first.id))
        XCTAssertEqual(RelayPresetStore(paths: paths, kind: .file).listSummaries().map(\.id), [second.id])
        XCTAssertNil(try reloaded.uri(for: first.id))
    }

    func testValidationRejectsInvalidURIsAndNames() throws {
        let store = RelayPresetStore(paths: paths, kind: .memory)
        XCTAssertThrowsError(try store.save(name: "空链接", uri: "   ")) { err in
            guard case RelayPresetStoreError.invalidURI = err else { return XCTFail("Unexpected error: \(err)") }
        }
        XCTAssertThrowsError(try store.save(name: "非法链接", uri: "https://example.com/sub")) { err in
            guard case RelayPresetStoreError.invalidURI = err else { return XCTFail("Unexpected error: \(err)") }
        }
        XCTAssertThrowsError(try store.save(name: "禁用协议", uri: "hysteria2://pass@198.51.100.10:443")) { err in
            guard case RelayPresetStoreError.invalidURI = err else { return XCTFail("Unexpected error: \(err)") }
        }
        XCTAssertThrowsError(try store.save(name: "  ", uri: "socks5://198.51.100.10:1080")) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .emptyName)
        }
        XCTAssertThrowsError(try store.save(name: String(repeating: "中", count: 41), uri: "socks5://198.51.100.10:1080")) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .nameTooLong(40))
        }
        XCTAssertTrue(store.listSummaries().isEmpty)
    }

    func testFilePermissionsSymlinkAndHardlinkRefusal() throws {
        let store = RelayPresetStore(paths: paths, kind: .file)
        let saved = try store.save(name: "东京", uri: "trojan://pass123@198.51.100.10:443")

        XCTAssertEqual(fileMode(paths.secretsDir), 0o700)
        XCTAssertEqual(fileMode(paths.relayPresetsDir), 0o700)
        XCTAssertEqual(fileMode(paths.relayPresetsFile), 0o600)

        // Loose file mode rejected.
        chmod(paths.relayPresetsFile.path, 0o644)
        XCTAssertThrowsError(try store.loadPresets()) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .insecureStorage)
        }
        XCTAssertThrowsError(try store.save(name: "新", uri: "socks5://198.51.100.11:1080"))
        chmod(paths.relayPresetsFile.path, 0o600)
        XCTAssertEqual(try store.loadPresets().map(\.id), [saved.id])

        // Hardlink rejected.
        let hardlink = root.appendingPathComponent("hardlink-presets.json")
        XCTAssertEqual(link(paths.relayPresetsFile.path, hardlink.path), 0)
        XCTAssertThrowsError(try store.loadPresets()) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .insecureStorage)
        }
        unlink(hardlink.path)
        XCTAssertEqual(try store.loadPresets().map(\.id), [saved.id])

        // Loose directory mode rejected on relay-presets/ and secrets/.
        chmod(paths.relayPresetsDir.path, 0o755)
        XCTAssertThrowsError(try store.loadPresets())
        XCTAssertThrowsError(try store.save(name: "新", uri: "socks5://198.51.100.11:1080"))
        chmod(paths.relayPresetsDir.path, 0o700)

        chmod(paths.secretsDir.path, 0o755)
        XCTAssertThrowsError(try store.loadPresets())
        chmod(paths.secretsDir.path, 0o700)

        // Symlink at presets.json rejected.
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let decoyFile = outside.appendingPathComponent("decoy.json")
        try FileOps.writeAtomically(Data("{\"version\":1,\"presets\":[]}".utf8), to: decoyFile, mode: 0o600)
        try FileManager.default.removeItem(at: paths.relayPresetsFile)
        try FileManager.default.createSymbolicLink(at: paths.relayPresetsFile, withDestinationURL: decoyFile)
        XCTAssertThrowsError(try store.loadPresets()) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .insecureStorage)
        }
        XCTAssertThrowsError(try store.save(name: "新", uri: "socks5://198.51.100.11:1080"))
        try FileManager.default.removeItem(at: paths.relayPresetsFile)

        // Symlink at secrets/relay-presets/ rejected.
        try FileManager.default.removeItem(at: paths.relayPresetsDir)
        try FileManager.default.createSymbolicLink(at: paths.relayPresetsDir, withDestinationURL: outside)
        XCTAssertThrowsError(try store.loadPresets()) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .insecureStorage)
        }
        XCTAssertThrowsError(try store.save(name: "新", uri: "socks5://198.51.100.11:1080"))
        try FileManager.default.removeItem(at: paths.relayPresetsDir)

        // Symlink at secrets/ rejected.
        try FileManager.default.removeItem(at: paths.secretsDir)
        try FileManager.default.createSymbolicLink(at: paths.secretsDir, withDestinationURL: outside)
        XCTAssertThrowsError(try store.loadPresets()) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .insecureStorage)
        }
        XCTAssertThrowsError(try store.save(name: "新", uri: "socks5://198.51.100.11:1080"))
    }

    func testMemoryKindWritesZeroFilesToDisk() throws {
        let store = RelayPresetStore(paths: paths, kind: .memory)
        let saved = try store.save(name: "内存预设", uri: "socks5://user:pass@198.51.100.10:1080")
        XCTAssertEqual(store.listSummaries().map(\.id), [saved.id])
        _ = try store.rename(id: saved.id, to: "改名后")
        XCTAssertEqual(store.listSummaries().first?.name, "改名后")
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.secretsDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.relayPresetsDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.relayPresetsFile.path))
        XCTAssertTrue(try store.delete(id: saved.id))
        XCTAssertTrue(store.listSummaries().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.secretsDir.path))
    }

    func testCorruptJSONPreservedWith0600AndFallsBackToEmpty() throws {
        try FileManager.default.createDirectory(at: paths.secretsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(paths.secretsDir.path, 0o700)
        try FileManager.default.createDirectory(at: paths.relayPresetsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(paths.relayPresetsDir.path, 0o700)

        let badBytes = Data("{ not valid json".utf8)
        try FileOps.writeAtomically(badBytes, to: paths.relayPresetsFile, mode: 0o600)

        let store = RelayPresetStore(paths: paths, kind: .file)
        XCTAssertTrue(store.listSummaries().isEmpty)
        let backup = try XCTUnwrap(store.lastCorruptionBackup)
        XCTAssertEqual(backup.lastPathComponent, "presets.json.corrupt")
        XCTAssertEqual(fileMode(backup), 0o600)
        XCTAssertEqual(try Data(contentsOf: backup), badBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.relayPresetsFile.path))

        // Store stays usable for new saves after recovery.
        let fresh = try store.save(name: "恢复后", uri: "socks5://198.51.100.12:1080")
        XCTAssertEqual(store.listSummaries().map(\.id), [fresh.id])
        XCTAssertEqual(fileMode(paths.relayPresetsFile), 0o600)
    }

    func testFileSecretStoreAccountIDsNeverIncludesRelayPresets() throws {
        let presetStore = RelayPresetStore(paths: paths, kind: .file)
        _ = try presetStore.save(name: "东京", uri: "vless://9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d@198.51.100.10:443")

        let secretStore = FileSecretStore(root: root)
        let accID = AccountID("env01")!
        try secretStore.save(ProxySecret(exit: "socks5://198.51.100.20:1080"), for: accID)

        let ids = try secretStore.accountIDs()
        XCTAssertEqual(ids, [accID])
        XCTAssertFalse(ids.map(\.rawValue).contains("relay-presets"))

        // Abandoned write sweep must not touch relay-presets/.
        try secretStore.clearAbandonedWrites(keepReplacement: { _ in false })
        XCTAssertEqual(try presetStore.loadPresets().count, 1)
    }

    func testCorruptArchiveAvoidsCaseInsensitiveCollisionOnAPFS() throws {
        try FileManager.default.createDirectory(at: paths.secretsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(paths.secretsDir.path, 0o700)
        try FileManager.default.createDirectory(at: paths.relayPresetsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(paths.relayPresetsDir.path, 0o700)

        let upperArchive = paths.relayPresetsDir.appendingPathComponent("presets.json.CORRUPT")
        let sentinelBytes = Data("existing-uppercase-archive-must-survive".utf8)
        try FileOps.writeAtomically(sentinelBytes, to: upperArchive, mode: 0o600)

        let corruptBytes = Data("{broken-json-payload-second".utf8)
        try FileOps.writeAtomically(corruptBytes, to: paths.relayPresetsFile, mode: 0o600)

        let store = RelayPresetStore(paths: paths, kind: .file)
        let backup = try XCTUnwrap(store.lastCorruptionBackup)
        XCTAssertNotEqual(backup.lastPathComponent.lowercased(), "presets.json.corrupt")
        XCTAssertTrue(backup.lastPathComponent.hasPrefix("presets.json.corrupt-"))
        XCTAssertEqual(fileMode(backup), 0o600)
        XCTAssertEqual(try Data(contentsOf: backup), corruptBytes)
        XCTAssertEqual(try Data(contentsOf: upperArchive), sentinelBytes)

        let saved = try store.save(name: "新预设", uri: "socks5://198.51.100.15:1080")
        XCTAssertEqual(store.listSummaries().map(\.id), [saved.id])
        XCTAssertEqual(try Data(contentsOf: upperArchive), sentinelBytes)
    }

    func testCorruptArchiveFailureAbortsWriteAndPreservesOriginalFileAndCache() throws {
        let store = RelayPresetStore(paths: paths, kind: .file)
        let original = try store.save(name: "已有预设", uri: "socks5://198.51.100.10:1080")
        XCTAssertEqual(store.listSummaries().map(\.id), [original.id])

        // Replace presets.json with corrupt content and make it immutable so rename fails with EPERM.
        let corruptBytes = Data("{corrupt-immutable-original".utf8)
        try FileOps.writeAtomically(corruptBytes, to: paths.relayPresetsFile, mode: 0o600)
        XCTAssertEqual(chflags(paths.relayPresetsFile.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(paths.relayPresetsFile.path, 0) }

        XCTAssertThrowsError(try store.save(name: "试图覆盖", uri: "socks5://198.51.100.11:1080")) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .corruptArchiveFailed)
        }
        XCTAssertThrowsError(try store.rename(id: original.id, to: "改名")) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .corruptArchiveFailed)
        }
        XCTAssertThrowsError(try store.delete(id: original.id)) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .corruptArchiveFailed)
        }

        // Corrupt original bytes on disk and in-memory cache both stay intact.
        XCTAssertEqual(try Data(contentsOf: paths.relayPresetsFile), corruptBytes)
        XCTAssertEqual(store.listSummaries().map(\.id), [original.id])
    }

    func testExclusiveRenameENOTSUPNeverFallsBackAndPreservesOriginalArchiveAndCache() throws {
        let store = RelayPresetStore(paths: paths, kind: .file)
        let original = try store.save(name: "已有预设", uri: "socks5://198.51.100.10:1080")
        XCTAssertEqual(store.listSummaries().map(\.id), [original.id])

        let existingArchive = paths.relayPresetsDir.appendingPathComponent("presets.json.corrupt")
        let archiveBytes = Data("existing-archive-must-not-change".utf8)
        try FileOps.writeAtomically(archiveBytes, to: existingArchive, mode: 0o600)

        let corruptBytes = Data("{corrupt-on-enotsup-volume".utf8)
        try FileOps.writeAtomically(corruptBytes, to: paths.relayPresetsFile, mode: 0o600)

        // Verify PrivateDirectory.renameEntryExclusive directly propagates ENOTSUP without falling back.
        let rootDir = try XCTUnwrap(try FileOps.PrivateDirectory.openTrustedRoot(root, create: false))
        let secretsDir = try XCTUnwrap(try rootDir.openDirectory("secrets", mode: 0o700))
        let presetsDir = try XCTUnwrap(try secretsDir.openDirectory("relay-presets", mode: 0o700))
        XCTAssertThrowsError(
            try presetsDir.renameEntryExclusive(from: "presets.json", to: "presets.json.corrupt-enotsup") { _, _, _ in
                errno = ENOTSUP
                return -1
            }
        ) { err in
            guard let posix = err as? FileOps.POSIXError else {
                return XCTFail("Expected FileOps.POSIXError, got \(err)")
            }
            XCTAssertEqual(posix.op, "renameatx_np")
            XCTAssertEqual(posix.code, ENOTSUP)
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: paths.relayPresetsDir.appendingPathComponent("presets.json.corrupt-enotsup").path
        ))

        // Verify RelayPresetStore aborts writes safely when renameEntryExclusive throws ENOTSUP.
        store.renameCorruptEntry = { dir, oldName, newName in
            try dir.renameEntryExclusive(from: oldName, to: newName) { _, _, _ in
                errno = ENOTSUP
                return -1
            }
        }
        XCTAssertThrowsError(try store.save(name: "新预设", uri: "socks5://198.51.100.11:1080")) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .corruptArchiveFailed)
        }
        XCTAssertThrowsError(try store.rename(id: original.id, to: "改名")) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .corruptArchiveFailed)
        }
        XCTAssertThrowsError(try store.delete(id: original.id)) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .corruptArchiveFailed)
        }

        XCTAssertEqual(try Data(contentsOf: paths.relayPresetsFile), corruptBytes)
        XCTAssertEqual(try Data(contentsOf: existingArchive), archiveBytes)
        XCTAssertEqual(store.listSummaries().map(\.id), [original.id])
    }

    func testWriteEnforcesMaxFileBytesLimitOnSaveAndRename() throws {
        let store = RelayPresetStore(paths: paths, kind: .file)
        let padChunk = String(repeating: "a", count: 4000)
        var savedIDs: [UUID] = []
        var idx = 0

        // Fill close to 256 KiB until adding another 4 KiB preset would exceed the cap.
        while true {
            let uri = "vless://9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d@198.51.100.10:443?sni=example.com&pad=\(idx)_\(padChunk)"
            do {
                let s = try store.save(name: "P\(idx)", uri: uri)
                savedIDs.append(s.id)
                idx += 1
            } catch RelayPresetStoreError.capacityExceeded {
                break
            }
            XCTAssertLessThan(idx, 100, "should hit 256 KiB cap within 100 entries")
        }

        XCTAssertFalse(savedIDs.isEmpty)
        let sizeBefore = try Data(contentsOf: paths.relayPresetsFile).count
        XCTAssertLessThanOrEqual(sizeBefore, RelayPresetStore.maxFileBytes)
        XCTAssertEqual(store.listSummaries().count, savedIDs.count)

        // Pad remaining bytes with a small entry so rename expansion crosses 256 KiB.
        let remaining = RelayPresetStore.maxFileBytes - sizeBefore
        if remaining > 400 {
            let fillerPad = String(repeating: "b", count: remaining - 330)
            let fillerURI = "vless://9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d@198.51.100.10:443?p=\(fillerPad)"
            let last = try store.save(name: "a", uri: fillerURI)
            savedIDs.append(last.id)
        }

        let targetID = try XCTUnwrap(savedIDs.last)
        let beforeRenameBytes = try Data(contentsOf: paths.relayPresetsFile)
        XCTAssertLessThanOrEqual(beforeRenameBytes.count, RelayPresetStore.maxFileBytes)

        // Expanding a 1-byte name to a 40-char CJK name (120 UTF-8 bytes) exceeds 256 KiB and must fail safely.
        let longCJKName = String(repeating: "中", count: 40)
        XCTAssertThrowsError(try store.rename(id: targetID, to: longCJKName)) { err in
            XCTAssertEqual(err as? RelayPresetStoreError, .capacityExceeded)
        }

        // Disk file and memory cache remain intact and reloadable.
        XCTAssertEqual(try Data(contentsOf: paths.relayPresetsFile), beforeRenameBytes)
        let reloaded = RelayPresetStore(paths: paths, kind: .file)
        XCTAssertEqual(try reloaded.loadPresets().count, savedIDs.count)
        XCTAssertNil(reloaded.lastCorruptionBackup)
    }
}

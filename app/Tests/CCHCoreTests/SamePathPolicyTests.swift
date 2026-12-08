import XCTest
@testable import CCHCore

final class SamePathPolicyTests: XCTestCase {
    func testSupportedAndRejectedPaths() {
        for path in ["/Users/alice/projects/app", "/Volumes/Work/repo", "/Volumes/Work"] {
            XCTAssertNil(SamePathPolicy.validateCandidate(path, existing: []))
        }
        for path in ["/Users/alice", "/tmp/foo", "/", "/Users/alice//app", "/Volumes/Work/.",
                     "/Users/alice/__cchouse_transfer__", "/Volumes/Work/" + String(repeating: "a", count: 256)] {
            XCTAssertEqual(SamePathPolicy.validateCandidate(path, existing: [], home: "/Users/bob"),
                           .unsupportedPath(FolderPolicy.display(path, home: "/Users/bob")))
        }
    }

    func testOverlapInBothOrdersAndDuplicate() {
        let parent = folder("/Volumes/Work/repo"), child = folder("/Volumes/Work/repo/sub")
        let overlap = SamePathPolicy.Issue.overlappingFolders(parent: parent.hostPath, child: child.hostPath)
        XCTAssertEqual(SamePathPolicy.validate(folders: [parent, child]), overlap)
        XCTAssertEqual(SamePathPolicy.validate(folders: [child, parent]), overlap)
        XCTAssertEqual(SamePathPolicy.validate(folders: [parent, parent]),
                       .overlappingFolders(parent: parent.hostPath, child: parent.hostPath))
        XCTAssertNil(SamePathPolicy.validate(folders: [parent, folder("/Volumes/Work/repo2")]))
    }

    func testConfigAndBackupDecodeLegacyDefault() throws {
        let id = try XCTUnwrap(AccountID("example"))
        let config = AccountConfig(id: id, displayName: "Example", macAddress: "", cpus: 2, memoryMiB: 3072,
                                   network: .offline, proxy: nil, samePath: true, machineIdB64: "")
        let data = try config.encoded()
        XCTAssertTrue(try AccountConfig.decode(data).samePath)
        XCTAssertFalse(try AccountConfig.decode(withoutSamePath(data)).samePath)

        let backup = BackupManifest.Account(suggestedID: id, displayName: "Example", cpus: 2, memoryMiB: 3072,
                                                       network: .offline, fixedNodeLocked: false, clipboardSync: true,
                                                       samePath: true)
        let backupData = try JSONEncoder().encode(backup)
        XCTAssertEqual(try JSONDecoder().decode(type(of: backup), from: backupData), backup)
        XCTAssertFalse(try JSONDecoder().decode(type(of: backup), from: withoutSamePath(backupData)).samePath)
    }

    func testOpen2SamePathWireCompatibility() throws {
        for samePath in [false, true] {
            let cwd = PTYFrame.Open2.Cwd.hostPath(shareName: "repo", relativeComponents: ["sub"], guestdBootID: "boot",
                                                  generation: 1, samePath: samePath)
            let data = try JSONEncoder().encode(cwd)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(fields.count, samePath ? 6 : 5)
            XCTAssertEqual(fields["same_path"] as? Bool, samePath ? true : nil)
            XCTAssertEqual(try JSONDecoder().decode(PTYFrame.Open2.Cwd.self, from: data), cwd)
        }
    }

    func testBindAndImageRequests() throws {
        let spec = GuestProtocol.BindSpec(shareName: "repo", hostPath: "/Volumes/Work/repo", readOnly: true)
        let bind = GuestProtocol.Request.syncBinds(guestdBootID: "boot", txID: "tx", generation: 1, binds: [spec])
        XCTAssertNil(bind.validate())
        let wire = try fields(bind)
        XCTAssertEqual(wire["op"] as? String, "sync_binds")
        XCTAssertEqual(wire["generation"] as? Int, 1)
        XCTAssertEqual((wire["binds"] as? [[String: Any]])?.first?["read_only"] as? Bool, true)
        XCTAssertNotNil(GuestProtocol.Request.syncBinds(guestdBootID: "boot", txID: "tx", generation: 1,
                                                       binds: Array(repeating: spec, count: 257)).validate())
        let digest = String(repeating: "a", count: 64)
        let begin = GuestProtocol.Request.clipboardImageBegin(transferID: "png_1", totalBytes: 3_145_728, sha256: digest)
        XCTAssertNil(begin.validate())
        XCTAssertEqual(try fields(begin)["ttl_ms"] as? Int, 30_000)
        for size in [0, 3_145_729] {
            XCTAssertNotNil(GuestProtocol.Request.clipboardImageBegin(transferID: "png", totalBytes: size, sha256: digest).validate())
        }
        XCTAssertNotNil(GuestProtocol.Request.clipboardImageBegin(transferID: "png", totalBytes: 8, sha256: digest.uppercased()).validate())
        for ttl in [999, 60_001] {
            XCTAssertNotNil(GuestProtocol.Request.clipboardImageBegin(transferID: "png", totalBytes: 8, sha256: digest, ttlMs: ttl).validate())
        }
        let chunk = GuestProtocol.Request.clipboardImageChunk(transferID: "png", dataBase64: "iVBORw0KGgo=")
        XCTAssertNil(chunk.validate())
        XCTAssertEqual(try fields(chunk)["data_base64"] as? String, "iVBORw0KGgo=")
        for data in ["", "not-base64", Data(repeating: 0, count: 1_048_577).base64EncodedString()] {
            XCTAssertNotNil(GuestProtocol.Request.clipboardImageChunk(transferID: "png", dataBase64: data).validate())
        }
        XCTAssertEqual(try fields(.clipboardImageCommit(transferID: "png"))["op"] as? String, "clipboard_image_commit")
        XCTAssertEqual(try fields(.clipboardImageClear)["op"] as? String, "clipboard_image_clear")
        for token in ["", "png!", String(repeating: "a", count: 65)] {
            XCTAssertNotNil(GuestProtocol.Request.clipboardImageCommit(transferID: token).validate())
        }
    }

    private func fields(_ request: GuestProtocol.Request) throws -> [String: Any] {
        let line = try request.line(id: "1")
        XCTAssertEqual(line.last, 10)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
    }

    private func withoutSamePath(_ data: Data) throws -> Data {
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields.removeValue(forKey: "same_path")
        return try JSONSerialization.data(withJSONObject: fields)
    }

    private func folder(_ path: String) -> AccountConfig.SharedFolder {
        .init(id: path, hostPath: path, guestMount: "/mnt/share/repo")
    }
}

import CCHCore
import CryptoKit
import Darwin
import XCTest
@testable import CCHouseKit

@MainActor
final class Stage2HostTests: XCTestCase {
    func testFenceSyncsAfterCommitAndVerifiesEachShareBeforeOpening() async throws {
        let good = GuestProtocol.BindSpec(shareName: "repo", hostPath: "/Volumes/Work/repo", readOnly: true)
        let bad = GuestProtocol.BindSpec(shareName: "sub", hostPath: "/Volumes/Work/sub", readOnly: false)
        let mismatch = GuestProtocol.BindSpec(shareName: "other", hostPath: "/Volumes/Work/other", readOnly: false)
        let transfer = GuestProtocol.BindSpec(shareName: AttachCwd.reservedShare, hostPath: "/Volumes/Work/export", readOnly: false)
        var requests: [GuestProtocol.Request] = []
        var enabled = true
        let fence = ShareFenceCoordinator(send: { request, _ in
            requests.append(request)
            let boot: String, tx: String, generation: UInt64
            var extra: GuestChannel.Body = [:]
            switch request {
            case .shareFenceBegin(let b, let t, let g), .shareFenceCommit(let b, let t, let g, _):
                (boot, tx, generation) = (b, t, g)
            case .syncBinds(let b, let t, let g, let specs):
                (boot, tx, generation) = (b, t, g)
                let results = specs.map { spec in
                    let path = spec == mismatch ? "/Volumes/Work/wrong" : spec.hostPath
                    return SendableJSON.object(["share_name": .string(spec.shareName), "host_path": .string(path),
                                                "ok": .bool(spec != bad), "error": .string("mount refused")])
                }
                extra["results"] = .array(results)
            default: throw RuntimeError("unexpected fixture request")
            }
            return ["ok": .bool(true), "guestd_boot_id": .string(boot), "tx_id": .string(tx),
                    "generation": .unsigned(generation)].merging(extra) { _, rhs in rhs }
        }, binds: { (enabled, [good, bad, mismatch, transfer]) }) { _ in
            [good, bad, mismatch].map { .init(shareName: $0.shareName, requireNewInode: false) }
        }
        defer { fence.stopped() }
        fence.connected(.init(["guestd_boot_id": .string("boot"), "capabilities": .array([.string("share_fence"), .string("same_path")])]))
        let ready = await fence.wait(timeout: 1) { fence.committed != nil }
        XCTAssertTrue(ready)
        let first = try XCTUnwrap(fence.committed)
        XCTAssertEqual(requests.map(\.op), ["share_fence_begin", "share_fence_commit", "sync_binds"])
        guard case .syncBinds(_, _, _, let sent) = requests.last else { return XCTFail("Missing bind sync") }
        XCTAssertEqual(sent, [good, bad, mismatch])
        XCTAssertEqual(first.samePathShares, [good.shareName])
        XCTAssertEqual(first.samePathErrors[bad.shareName], "mount refused")
        XCTAssertNotNil(first.samePathErrors[mismatch.shareName])
        let root = FolderSnapshot(realPath: bad.hostPath, identity: .init(dev: 1, ino: 2))
        let refused = ControlServer.sharedWorkingDirectory(snapshot: first, name: bad.shareName, parts: [],
                                                          root: root, display: "~/share/sub", samePath: true)
        guard case .failure(let refusal) = refused else { return XCTFail("Failed bind opened a session") }
        XCTAssertEqual(ControlResponse.parse(refusal.data)?.code, "cwd_unavailable")
        let mapped = try ControlServer.sharedWorkingDirectory(
            snapshot: first, name: good.shareName, parts: ["child"],
            root: .init(realPath: good.hostPath, identity: root.identity), display: "~/share/repo/child", samePath: true).get()
        XCTAssertEqual(mapped.shown, "/Volumes/Work/repo/child")
        XCTAssertEqual(mapped.cwd, .hostPath(shareName: "repo", relativeComponents: ["child"],
                                             guestdBootID: "boot", generation: first.generation, samePath: true))

        enabled = false
        fence.remount()
        let remounted = await fence.wait(timeout: 1) { fence.committed != nil }
        XCTAssertTrue(remounted)
        XCTAssertEqual(Array(requests.suffix(3)).map(\.op), ["share_fence_begin", "share_fence_commit", "sync_binds"])
        guard case .syncBinds(_, _, let generation, let detached) = requests.last else { return XCTFail("Missing detach sync") }
        XCTAssertGreaterThan(generation, first.generation)
        XCTAssertEqual(detached, [])
        XCTAssertTrue(fence.committed?.samePathShares.isEmpty == true)

        // The opt-out also owes a detach when the peer disconnects before the remount.
        fence.disconnected()
        fence.remount(detachSamePath: true)
        fence.connected(.init(["guestd_boot_id": .string("boot"), "capabilities": .array([.string("share_fence"), .string("same_path")])]))
        let reconnected = await fence.wait(timeout: 1) { fence.committed != nil }
        XCTAssertTrue(reconnected)
        guard case .syncBinds(_, _, _, let afterReconnect) = requests.last else { return XCTFail("Missing reconnect detach") }
        XCTAssertTrue(afterReconnect.isEmpty)
    }

    func testAccountEnableAndAddRefuseOverlapBeforeMutation() throws {
        let parent = AccountConfig.SharedFolder(id: "parent", hostPath: "/Volumes/Work/repo", guestMount: "/mnt/share/repo")
        let child = AccountConfig.SharedFolder(id: "child", hostPath: "/Volumes/Work/repo/sub", guestMount: "/mnt/share/sub")
        try withModel(folders: [parent, child]) { model, runtime in
            model.setSamePath(true, for: runtime)
            XCTAssertFalse(runtime.config.samePath)
            guard case .error(let message) = model.dialog else { return XCTFail("Expected overlap dialog") }
            XCTAssertTrue(message.contains("重叠"))
        }
        try withModel(folders: [parent]) { model, runtime in
            try runtime.setSamePath(true)
            let snapshot = FolderSnapshot(realPath: child.hostPath, identity: .init(dev: 1, ino: 2))
            XCTAssertThrowsError(try runtime.addFolder(snapshot)) {
                XCTAssertEqual($0 as? SamePathPolicy.Issue, .overlappingFolders(parent: parent.hostPath, child: child.hostPath))
            }
            XCTAssertFalse(model.addFolder(snapshot, to: runtime))
            XCTAssertEqual(runtime.config.sharedFolders.map(\.id), [parent.id])
        }
    }

    func testAddingFolderWarnsOnlyForConnectedTerminalsBeforeSaving() async throws {
        try await withServer { fixture in
            let rt = fixture.runtime, model = fixture.model
            let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: project) }
            let snap = try FolderPolicy.inspect(project.path)
            @MainActor func promptWarning() throws -> Bool? {
                guard case .failure(let refusal) = fixture.server.resolveCwd(project.path, share: .ask, rt: rt, model: model)
                else { throw RuntimeError("Expected a share question") }
                XCTAssertEqual(ControlResponse.parse(refusal.data)?.code, "folder_unshared")
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: refusal.data) as? [String: Any])
                return fields["share_interrupt_warning"] as? Bool
            }

            XCTAssertNil(try promptWarning())
            rt.externalSessionOpened() // A reservation alone is not a connected terminal.
            XCTAssertNil(try promptWarning())
            rt.externalSessionClosed()
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.ENOTSOCK) }
            defer { Darwin.close(pair[1]) }
            let fd = pair[0]
            rt.terminal.adopt(fd: fd, owner: nil, release: { Darwin.close(fd) }, cwd: nil)
            XCTAssertEqual(try promptWarning(), true)
            let before = rt.shareFence.revision
            XCTAssertFalse(model.confirmFolder(snap, alias: "project", to: rt))
            guard case .folderWarning(_, let selected, let warning, let alias) = model.dialog else {
                return XCTFail("Expected cancellable warning")
            }
            XCTAssertEqual(selected, snap)
            XCTAssertEqual(alias, "project")
            XCTAssertNil(warning.sensitive)
            XCTAssertEqual(warning.message, AttachCwd.interruptWarning)
            model.dialog = nil
            XCTAssertTrue(rt.config.sharedFolders.isEmpty)
            XCTAssertEqual(rt.shareFence.revision, before)
            rt.terminal.close()
            XCTAssertNil(try promptWarning())
            _ = try await fixture.openTTY()
            XCTAssertEqual(try promptWarning(), true)
            XCTAssertNil(try fixture.server.resolveCwd(project.path, share: .skip, rt: rt, model: model).get().0)
            XCTAssertTrue(rt.config.sharedFolders.isEmpty)
            // Older clients still send only the original directory approval.
            let result = try fixture.server.resolveCwd(project.path, share: .allow(snap.identity), rt: rt, model: model).get()
            XCTAssertNotNil(result.0)
            XCTAssertTrue(result.1?.contains("重新打开文件") == true)
            XCTAssertEqual(rt.config.sharedFolders.map(\.hostPath), [snap.realPath])
        }
    }

    func testSamePathNonTTYSessionKeepsPostShareNoticeWithoutConfirmation() throws {
        // The preview runtime never mounts the folder. Use the test sources because
        // the system temporary directory is usually outside the same-path roots.
        let project = try FolderPolicy.inspect(URL(fileURLWithPath: #filePath).deletingLastPathComponent().path)
        guard SamePathPolicy.validateCandidate(project.realPath, existing: []) == nil else {
            throw XCTSkip("Checkout outside same-path roots")
        }
        try withModel(folders: []) { model, rt in
            try rt.setSamePath(true)
            rt.applyUIPreviewState(mode: .offline, claude: nil, externalSessions: 1)
            XCTAssertTrue(model.confirmFolder(project, alias: "project", to: rt))
            XCTAssertNil(model.dialog)
            XCTAssertTrue(model.toast?.message.contains("重开会话") == true)
        }
    }

    /// The folder was moved away (and kept) and another one was created under the same name.
    func testAddingAReplacedFolderPointsToReauthorizationAndKeepsTheRecord() async throws {
        let (root, model, rt) = try makeModel()
        defer {
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: parent) }
        let project = parent.appendingPathComponent("project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let original = FolderPolicy.makeFolder(try FolderPolicy.inspect(project.path), existing: [],
                                               readOnly: true, alias: "custom", root: rt.config.shareRoot)
        try rt.setFolders([original])
        try fm.moveItem(at: project, to: parent.appendingPathComponent("moved"))
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        let picked = try FolderPolicy.inspect(project.path)
        XCTAssertFalse(rt.config.samePath)

        XCTAssertFalse(model.confirmFolder(picked, alias: "project", to: rt))
        XCTAssertEqual(rt.config.sharedFolders, [original], "no second record, and nothing re-approved by itself")
        guard case .error(let message)? = model.dialog else { return XCTFail("expected guidance") }
        XCTAssertEqual(message, "「project」已在列表中，需要重新授权。请点它右侧的「重新授权」，名称和读写权限不变。")
        for _ in 0..<100 where rt.changedFolderIDs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(rt.folderUnavailable(original)?.reauthorizationTitle, "重新授权")

        // The existing action keeps the record, its name and read-only.
        guard case .replace(let folders, let updated) = FolderPolicy.planReauthorization(
            existing: original, picked: picked, in: rt.config.sharedFolders, shareRoot: rt.config.shareRoot,
            samePath: false, dataRoot: rt.paths.root.path) else { return XCTFail("expected a replacement") }
        try rt.setFolders(folders, reauthorizing: original.id)
        XCTAssertEqual(rt.config.sharedFolders.map(\.id), [original.id])
        XCTAssertEqual(updated.shareName, "custom")
        XCTAssertTrue(updated.readOnly)
        model.dialog = nil
        XCTAssertFalse(model.confirmFolder(picked, alias: "project", to: rt))
        XCTAssertNil(model.dialog)
        XCTAssertEqual(model.toast?.message, "已在列表中")

        // Earlier versions left two records for the path. Once both are stale, one has to go first.
        let extra = FolderPolicy.makeFolder(picked, existing: rt.config.sharedFolders, root: rt.config.shareRoot)
        try rt.setFolders(rt.config.sharedFolders + [extra])
        let both = rt.config.sharedFolders
        try fm.moveItem(at: project, to: parent.appendingPathComponent("moved-again"))
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        XCTAssertFalse(model.confirmFolder(try FolderPolicy.inspect(project.path), alias: "project", to: rt))
        guard case .error(let advice)? = model.dialog else { return XCTFail("expected guidance") }
        XCTAssertEqual(advice, "「project」在列表中有多条记录。请对照终端路径移除多余的，再点保留那条右侧的「重新授权」。")
        XCTAssertEqual(rt.config.sharedFolders, both)
    }

    /// A name with a space still mounts, although a new folder could not take it.
    func testReauthorizingTheSamePathKeepsALegacyName() throws {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: place) }
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let picked = try FolderPolicy.inspect(place.path)
        let legacy = AccountConfig.SharedFolder(id: "legacy", hostPath: picked.realPath, guestMount: "/home/claude/share/legacy alias",
                                                readOnly: true, identity: .init(dev: 1, ino: 2))
        guard case .replace(_, let updated) = FolderPolicy.planReauthorization(
            existing: legacy, picked: picked, in: [legacy], shareRoot: "/home/claude/share",
            samePath: false, dataRoot: "/tmp/cch-none") else { return XCTFail("expected a replacement") }
        XCTAssertEqual(updated.guestMount, legacy.guestMount)
        XCTAssertEqual(updated.id, legacy.id)
        XCTAssertTrue(updated.readOnly)
        XCTAssertEqual(updated.identity, picked.identity)
    }

    func testOverviewNoTerminalSharesImmediatelyAndConnectedConfirmationRevalidates() throws {
        try withModel(folders: []) { model, rt in
            let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: parent) }
            let a = parent.appendingPathComponent("alpha"), b = parent.appendingPathComponent("beta")
            for dir in [a, b] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
            rt.applyUIPreviewState(mode: .offline, claude: nil, externalSessions: 1)
            XCTAssertTrue(model.confirmFolder(try FolderPolicy.inspect(a.path), alias: "alpha", to: rt))
            XCTAssertNil(model.dialog)
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.ENOTSOCK) }
            let fd = pair[0]
            rt.terminal.adopt(fd: fd, owner: nil, release: { Darwin.close(fd) }, cwd: nil)
            defer { rt.terminal.close(); Darwin.close(pair[1]) }
            XCTAssertFalse(model.confirmFolder(try FolderPolicy.inspect(b.path), alias: "beta", to: rt))
            guard case .folderWarning(_, let selected, let warning, let alias) = model.dialog else {
                return XCTFail("Expected a warning before save")
            }
            model.dialog = nil
            try FileManager.default.moveItem(at: b, to: parent.appendingPathComponent("moved"))
            try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
            XCTAssertFalse(model.addFolder(selected, to: rt, sensitiveAck: warning.sensitive != nil, alias: alias))
            XCTAssertEqual(rt.config.sharedFolders.map(\.shareName), ["alpha"])
            model.dialog = nil
            XCTAssertFalse(model.confirmFolder(try FolderPolicy.inspect(b.path), alias: "beta", to: rt))
            guard case .folderWarning(_, let fresh, let next, let name) = model.dialog else {
                return XCTFail("Expected a new warning")
            }
            model.dialog = nil
            XCTAssertTrue(model.addFolder(fresh, to: rt, sensitiveAck: next.sensitive != nil, alias: name))
            XCTAssertEqual(rt.config.sharedFolders.map(\.shareName), ["alpha", "beta"])
            XCTAssertEqual(model.toast?.message, AttachCwd.reopenNotice)
        }
    }

    /// SwiftUI clears the alert binding after the button action, which used to swallow the refusal.
    func testRefusedFolderIsReportedAfterTheWarningCloses() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = parent.appendingPathComponent("alpha")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (root, model, rt) = try makeModel()
        defer {
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }
        for sensitive in [nil, FolderPolicy.Warning.sensitive("~/.ssh")] {
            let shown = try FolderPolicy.inspect(folder.path)
            let warning = try XCTUnwrap(OverviewSpec.FolderWarning(sensitive: sensitive, connected: true))
            model.dialog = .folderWarning(rt, snapshot: shown, warning: warning, alias: "alpha")
            try FileManager.default.moveItem(at: folder, to: parent.appendingPathComponent(UUID().uuidString))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            XCTAssertFalse(model.addFolder(shown, to: rt, sensitiveAck: sensitive != nil, alias: "alpha"))
            model.dialog = nil
            let deadline = ContinuousClock.now + .seconds(2)
            while model.dialog == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            guard case .error(let message)? = model.dialog else { return XCTFail("The refusal was not shown") }
            XCTAssertTrue(message.contains("没有共享") && message.contains("重新添加"), message)
            XCTAssertTrue(rt.config.sharedFolders.isEmpty)
            model.dialog = nil
        }
    }

    func testTextAndInvalidTokenNeverReadImagePayload() async throws {
        try await withServer { fixture in
            let token = try await fixture.openTTY()
            var reads = 0
            fixture.server.hasPasteboardImage = { false }
            fixture.server.readPasteboardPNG = { reads += 1; return nil }

            let text = try await fixture.paste(token)
            XCTAssertEqual(text.disposition, "passthrough")
            XCTAssertEqual(reads, 0)
            fixture.server.hasPasteboardImage = { true }
            let invalid = try await fixture.paste(UUID().uuidString)
            XCTAssertEqual(invalid.code, "bad_request")
            XCTAssertEqual(reads, 0)
        }
    }

    func testDirectImagePasteUploadsChunksWithDigestAndReturnsNotice() async throws {
        try await withServer { fixture in
            let token = try await fixture.openTTY()
            let png = GuestProtocol.pngSignature + Data(repeating: 1, count: 768 * 1024)
            let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            fixture.server.readPasteboardPNG = { png }
            for _ in 1...2 {
                let ready = try await fixture.paste(token)
                XCTAssertEqual(ready.disposition, "ready")
                XCTAssertEqual(ready.notice, ControlServer.imagePastedNotice(for: fixture.runtime))
                let requests = Array(fixture.sent.suffix(4))
                XCTAssertEqual(requests.map(\.op), ["clipboard_image_begin", "clipboard_image_chunk",
                                                    "clipboard_image_chunk", "clipboard_image_commit"])
                guard case .clipboardImageBegin(let id, let count, let hash, let ttl) = requests[0],
                      case .clipboardImageChunk(let firstID, let first) = requests[1],
                      case .clipboardImageChunk(let secondID, let second) = requests[2],
                      case .clipboardImageCommit(let commitID) = requests[3] else { return XCTFail("Unexpected image requests") }
                XCTAssertEqual(count, png.count)
                XCTAssertEqual(hash, digest)
                XCTAssertEqual(ttl, 30_000)
                XCTAssertEqual([firstID, secondID, commitID], [id, id, id])
                let firstBytes = try XCTUnwrap(Data(base64Encoded: first))
                XCTAssertEqual(firstBytes.count, 768 * 1024)
                XCTAssertEqual(firstBytes + (try XCTUnwrap(Data(base64Encoded: second))), png)
            }
        }
    }

    func testMultiAccountImagePasteRoutesToTargetAccountAndStaleBootRefuses() async throws {
        let root = URL(fileURLWithPath: "/tmp/cch-stage2-multi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let secrets = MemorySecretStore()
        let store = AccountStore(paths: paths, secrets: secrets)
        try store.prepareDirectories()
        let firstID = try XCTUnwrap(AccountID("first"))
        let secondID = try XCTUnwrap(AccountID("second"))
        try store.save(.init(id: firstID, displayName: "First", macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 3072,
                             network: .offline, proxy: nil, sharedFolders: [], machineIdB64: "AAAA"))
        try store.save(.init(id: secondID, displayName: "Second", macAddress: "02:11:22:33:44:56", cpus: 2, memoryMiB: 3072,
                             network: .offline, proxy: nil, sharedFolders: [], machineIdB64: "AAAB"))
        let model = try AppModel(paths: paths, secrets: secrets)
        model.shutdownControl()
        let first = try XCTUnwrap(model.runtime(firstID))
        let second = try XCTUnwrap(model.runtime(secondID))
        let fixture = ImageFixture(model: model, runtimes: [first, second])
        defer { fixture.close() }
        try fixture.server.start()
        for rt in [first, second] {
            let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
            rt.didStartMachine(for: instance, scheduleDeadline: { _ in }) {}
            rt.confirmGuestPing(for: instance, body: ["guestd_boot_id": .string("boot-\(rt.id.rawValue)"),
                                                      "capabilities": .array([.string("clipboard_image")])])
        }

        let firstToken = try await fixture.openTTY(for: first, bootID: "boot-first")
        XCTAssertTrue(first.hasConnectedTerminal(in: fixture.server))
        XCTAssertFalse(second.hasConnectedTerminal(in: fixture.server))
        let secondToken = try await fixture.openTTY(for: second, bootID: "boot-second")
        fixture.server.readPasteboardPNG = { GuestProtocol.pngSignature }

        let firstReply = try await fixture.paste(firstToken, account: firstID)
        XCTAssertEqual(firstReply.disposition, "ready")
        XCTAssertTrue(firstReply.notice?.contains("First") == true, firstReply.notice ?? "nil")

        let secondReply = try await fixture.paste(secondToken, account: secondID)
        XCTAssertEqual(secondReply.disposition, "ready")
        XCTAssertTrue(secondReply.notice?.contains("Second") == true, secondReply.notice ?? "nil")

        // A rebooted VM invalidates the prior session's paste token.
        let newBoot = first.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        first.didStartMachine(for: newBoot, scheduleDeadline: { _ in }) {}
        first.confirmGuestPing(for: newBoot, body: ["guestd_boot_id": .string("new-boot")])
        let stale = try await fixture.paste(firstToken, account: firstID)
        XCTAssertEqual(stale.code, "bad_request")
    }

    func testOversizedImageNeverBeginsUploadAndFailedCommitClears() async throws {
        try await withServer { fixture in
            let token = try await fixture.openTTY()
            fixture.server.readPasteboardPNG = {
                GuestProtocol.pngSignature + Data(repeating: 0, count: GuestProtocol.clipboardImageMax)
            }
            let oversized = try await fixture.paste(token)
            XCTAssertEqual(oversized.disposition, "cancelled")
            XCTAssertTrue(oversized.notice?.contains("3 MiB") == true)
            XCTAssertTrue(fixture.sent.isEmpty)

            fixture.server.readPasteboardPNG = { GuestProtocol.pngSignature }
            fixture.failCommit = true
            let failed = try await fixture.paste(token)
            XCTAssertEqual(failed.disposition, "cancelled")
            XCTAssertEqual(fixture.sent.map(\.op), ["clipboard_image_begin", "clipboard_image_chunk",
                                                    "clipboard_image_commit", "clipboard_image_clear"])
        }
    }

    func testLegacyClipboardFalseConfigLoadsAlwaysOnAndPastesImageDirectly() async throws {
        let root = URL(fileURLWithPath: "/tmp/cch-stage2-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let secrets = MemorySecretStore()
        let store = AccountStore(paths: paths, secrets: secrets)
        try store.prepareDirectories()
        // Write raw legacy JSON containing clipboard_sync: false in both state.json and config.json.
        try Data(#"{"clipboard_sync":false}"#.utf8).write(to: paths.stateFile)
        let goodID = try XCTUnwrap(AccountID("good"))
        try FileManager.default.createDirectory(at: paths.accountDir(goodID), withIntermediateDirectories: true)
        let rawConfig = """
        {"id":"good","display_name":"Good","mac_address":"02:11:22:33:44:55","cpus":2,"memory_mib":3072,
         "network":{"mode":"offline"},"shared_folders":[],"clipboard_sync":false,
         "created_at":"2026-12-01T18:00:00Z","machine_id_b64":"AAAA"}
        """
        try Data(rawConfig.utf8).write(to: paths.configFile(goodID))

        let model = try AppModel(paths: paths, secrets: secrets)
        model.shutdownControl()
        XCTAssertTrue(model.global.clipboardSync)
        let rt = try XCTUnwrap(model.runtime(goodID))
        XCTAssertTrue(rt.config.clipboardSync)
        XCTAssertTrue(rt.clipboardSyncEnabled)

        let fixture = ImageFixture(model: model, runtimes: [rt])
        defer { fixture.close() }
        try fixture.server.start()
        let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }) {}
        rt.confirmGuestPing(for: instance, body: ["guestd_boot_id": .string("boot-good"),
                                                  "capabilities": .array([.string("clipboard_image")])])
        let token = try await fixture.openTTY(for: rt, bootID: "boot-good")
        fixture.server.readPasteboardPNG = { GuestProtocol.pngSignature }
        let pasted = try await fixture.paste(token, account: goodID)
        XCTAssertEqual(pasted.disposition, "ready")
        XCTAssertEqual(pasted.notice, ControlServer.imagePastedNotice(for: rt))
    }

    func testLegacyLayoutRefusalAlertOffersArchiveOnlyForVersions1And2() {
        let paths = CCHPaths(root: URL(fileURLWithPath: "/tmp/cchouse-legacy-test", isDirectory: true))
        for version in ["1", "2"] {
            let err = DataLayout.Refusal.unsupportedVersion(root: paths.root.path, version: version)
            let built = AppDelegate.makeDataRootRefusalAlert(paths: paths, error: err, allowArchive: true)
            XCTAssertEqual(built.archivableVersion, version)
            XCTAssertEqual(built.alert.messageText, "检测到早期版本的旧数据，与当前版本不兼容")
            XCTAssertTrue(built.alert.informativeText.contains("布局版本 \(version)"))
            XCTAssertTrue(built.alert.informativeText.contains("绝不删除"))
            XCTAssertEqual(built.alert.buttons.map(\.title), ["保留旧数据并全新开始", "在访达中显示", "退出"])
            XCTAssertEqual(AppDelegate.dataRootRefusalAction(response: .alertFirstButtonReturn, archivableVersion: built.archivableVersion),
                           .archiveAndContinue(version: version))
            XCTAssertEqual(AppDelegate.dataRootRefusalAction(response: .alertSecondButtonReturn, archivableVersion: built.archivableVersion),
                           .revealInFinder)
            XCTAssertEqual(AppDelegate.dataRootRefusalAction(response: .alertThirdButtonReturn, archivableVersion: built.archivableVersion),
                           .quit)
        }

        let strictErrors: [DataLayout.Refusal] = [
            .unsupportedVersion(root: paths.root.path, version: "4"),
            .unsupportedVersion(root: paths.root.path, version: "空"),
            .legacyCLI(root: paths.root.path, evidence: "front.env"),
            .unmarked(root: paths.root.path),
            .notDirectory(root: paths.root.path),
            .io(root: paths.root.path, reason: "EACCES"),
        ]
        for err in strictErrors {
            let built = AppDelegate.makeDataRootRefusalAlert(paths: paths, error: err, allowArchive: true)
            XCTAssertNil(built.archivableVersion, "\(err)")
            XCTAssertEqual(built.alert.messageText, "无法使用数据目录")
            XCTAssertEqual(built.alert.buttons.map(\.title), ["退出", "在访达中显示"])
            XCTAssertEqual(AppDelegate.dataRootRefusalAction(response: .alertFirstButtonReturn, archivableVersion: nil), .quit)
            XCTAssertEqual(AppDelegate.dataRootRefusalAction(response: .alertSecondButtonReturn, archivableVersion: nil), .revealInFinder)
        }

        // Even v2 refuses archiving when allowArchive is false (post-prepare race refusal).
        let disallowed = AppDelegate.makeDataRootRefusalAlert(
            paths: paths,
            error: DataLayout.Refusal.unsupportedVersion(root: paths.root.path, version: "2"),
            allowArchive: false
        )
        XCTAssertNil(disallowed.archivableVersion)
        XCTAssertEqual(disallowed.alert.buttons.map(\.title), ["退出", "在访达中显示"])
    }

    private func withModel(folders: [AccountConfig.SharedFolder], _ work: (AppModel, AccountRuntime) throws -> Void) throws {
        let (root, model, runtime) = try makeModel(folders: folders)
        defer {
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }
        try work(model, runtime)
    }

    private func makeModel(folders: [AccountConfig.SharedFolder] = []) throws -> (URL, AppModel, AccountRuntime) {
        let root = URL(fileURLWithPath: "/tmp/cch-stage2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let paths = CCHPaths(root: root)
        let secrets = MemorySecretStore()
        let store = AccountStore(paths: paths, secrets: secrets)
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("example"))
        try store.save(.init(id: id, displayName: "Example", macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 3072,
                             network: .offline, proxy: nil, sharedFolders: folders, machineIdB64: "AAAA"))
        let model = try AppModel(paths: paths, secrets: secrets)
        return (root, model, try XCTUnwrap(model.runtime(id)))
    }

    private func withServer(_ work: (ImageFixture) async throws -> Void) async throws {
        let (root, model, runtime) = try makeModel()
        model.shutdownControl()
        let fixture = ImageFixture(model: model, runtime: runtime)
        defer {
            fixture.close()
            try? FileManager.default.removeItem(at: root)
        }
        try fixture.server.start()
        let instance = runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }) {}
        runtime.confirmGuestPing(for: instance, body: ["guestd_boot_id": .string("boot"),
                                                       "capabilities": .array([.string("clipboard_image")])])
        try await work(fixture)
    }

    @MainActor
    private final class ImageFixture {
        let model: AppModel
        let runtime: AccountRuntime
        let runtimes: [AccountRuntime]
        let server: ControlServer
        var sent: [GuestProtocol.Request] = []
        var failCommit = false
        private var peers: [Int32] = []

        convenience init(model: AppModel, runtime: AccountRuntime) {
            self.init(model: model, runtimes: [runtime])
        }

        init(model: AppModel, runtimes: [AccountRuntime]) {
            self.model = model
            self.runtime = runtimes[0]
            self.runtimes = runtimes
            server = ControlServer(path: model.store.paths.controlSocket, model: model)
            server.hasPasteboardImage = { true }
            server.pasteboardChangeCount = { 1 }
            server.sendImageRequest = { [weak self] rt, request in
                guard let self, self.runtimes.contains(where: { $0 === rt }) else { throw RuntimeError("unexpected account") }
                self.sent.append(request)
                if self.failCommit, case .clipboardImageCommit = request { throw RuntimeError("fixture refused commit") }
                return ["ok": .bool(true)]
            }
        }

        func close() {
            server.stop()
            runtimes.forEach { $0.teardown(error: nil) }
            peers.forEach { Darwin.close($0) }
        }

        func openTTY() async throws -> String {
            try await openTTY(for: runtime, bootID: "boot")
        }

        func openTTY(for rt: AccountRuntime, bootID: String) async throws -> String {
            let client = try pair(), guest = try pair()
            let pending = server.reserveSession(client.0, rt, strict: true)
            pending.connection = ControlServer.GuestSocket(guest.0, release: { Darwin.close(guest.0) })
            let open = PTYFrame.Open2(cols: 80, rows: 24, cmd: ["cat"], tty: true, stdin: nil,
                                      cwd: .guestHome, requiredCaps: AttachV2.baseCaps)
            let opened = PTYFrame.Opened(caps: open.requiredCaps, cgroupReap: false, guestdBootID: bootID)
            let bytes = PTYFrame(.opened, try JSONEncoder().encode(opened)).encoded()
            XCTAssertEqual(bytes.withUnsafeBytes { write(guest.1, $0.baseAddress, $0.count) }, bytes.count)
            server.negotiate(pending, open: open, shown: nil, notice: nil, instance: nil)
            let response = try await Task.detached { try Self.readLine(client.1) }.value
            return try XCTUnwrap(ControlResponse.parse(response)?.pasteToken)
        }

        func paste(_ token: String, account: AccountID? = nil) async throws -> ControlResponse.Parsed {
            let address = try XCTUnwrap(ControlServer.address(model.store.paths.controlSocket.path))
            let request = ControlRequest.pasteClipboardImage(account ?? runtime.id, pasteToken: token).line()
            let reply = try await Task.detached {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                guard fd >= 0 else { throw POSIXError(.ENOTSOCK) }
                defer { Darwin.close(fd) }
                var address = address
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
                let count = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                guard count == request.count else { throw POSIXError(.EIO) }
                return try Self.readLine(fd)
            }.value
            return try XCTUnwrap(ControlResponse.parse(reply))
        }

        private func pair() throws -> (Int32, Int32) {
            var fds: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.ENOTSOCK) }
            for fd in fds { _ = fcntl(fd, F_SETNOSIGPIPE, 1) }
            peers.append(fds[1])
            return (fds[0], fds[1])
        }

        nonisolated private static func readLine(_ fd: Int32) throws -> Data {
            var data = Data(), byte: UInt8 = 0
            while data.count <= 64 * 1024 {
                var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&ready, 1, 2000) == 1, read(fd, &byte, 1) == 1 else { throw POSIXError(.ETIMEDOUT) }
                if byte == 10 { return data }
                data.append(byte)
            }
            throw POSIXError(.EMSGSIZE)
        }
    }
}

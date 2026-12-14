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

    func testTextAndCancelNeverReadImagePayload() async throws {
        try await withServer { fixture in
            let token = try await fixture.openTTY()
            var prompts = 0, reads = 0
            fixture.server.hasPasteboardImage = { false }
            fixture.server.confirmImagePaste = { _ in prompts += 1; return .cancel }
            fixture.server.readPasteboardPNG = { reads += 1; return nil }

            let text = try await fixture.paste(token)
            XCTAssertEqual(text.disposition, "passthrough")
            XCTAssertEqual(prompts, 0)
            fixture.server.hasPasteboardImage = { true }
            let cancelled = try await fixture.paste(token)
            XCTAssertEqual(cancelled.disposition, "cancelled")
            XCTAssertEqual(prompts, 1)
            XCTAssertEqual(reads, 0)
            let invalid = try await fixture.paste(UUID().uuidString)
            XCTAssertEqual(invalid.code, "bad_request")
            XCTAssertEqual(prompts, 1)
        }
    }

    func testApproveOnceUploadsChunksWithDigestAndPromptsAgain() async throws {
        try await withServer { fixture in
            let token = try await fixture.openTTY()
            let png = GuestProtocol.pngSignature + Data(repeating: 1, count: 768 * 1024)
            let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            var prompts = 0
            fixture.server.confirmImagePaste = { rt in
                XCTAssertEqual(rt.id, fixture.runtime.id)
                prompts += 1
                return .once
            }
            fixture.server.readPasteboardPNG = { png }
            for expected in [1, 2] {
                let ready = try await fixture.paste(token)
                XCTAssertEqual(ready.disposition, "ready")
                XCTAssertEqual(prompts, expected)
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

    func testSessionApprovalScopesAndOptOutRevokesImmediately() async throws {
        try await withServer { fixture in
            let first = try await fixture.openTTY(), second = try await fixture.openTTY()
            var prompts = 0, reads = 0
            fixture.server.confirmImagePaste = { _ in prompts += 1; return .allowSession }
            fixture.server.readPasteboardPNG = { reads += 1; return GuestProtocol.pngSignature }
            for token in [first, first, second] {
                let reply = try await fixture.paste(token)
                XCTAssertEqual(reply.disposition, "ready")
            }
            XCTAssertEqual(prompts, 2)
            fixture.runtime.setClipboardSync(false)
            let disabled = try await fixture.paste(first)
            XCTAssertEqual(disabled.disposition, "cancelled")
            XCTAssertTrue(disabled.notice?.contains("已关闭") == true, disabled.notice ?? "nil")
            XCTAssertTrue(disabled.notice?.contains("概览") == true, disabled.notice ?? "nil")
            XCTAssertTrue(disabled.notice?.contains("剪贴板同步") == true, disabled.notice ?? "nil")
            XCTAssertEqual(reads, 3)
            fixture.runtime.setClipboardSync(true)
            for token in [first, second] {
                let reply = try await fixture.paste(token)
                XCTAssertEqual(reply.disposition, "ready")
            }
            XCTAssertEqual(prompts, 4)
            XCTAssertEqual(reads, 5)
            let newBoot = fixture.runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
            fixture.runtime.didStartMachine(for: newBoot, scheduleDeadline: { _ in }) {}
            fixture.runtime.confirmGuestPing(for: newBoot, body: ["guestd_boot_id": .string("new-boot")])
            let stale = try await fixture.paste(first)
            XCTAssertEqual(stale.code, "bad_request")
        }
    }

    func testOptOutDuringConfirmationPreventsApprovalAfterReenable() async throws {
        try await withServer { fixture in
            let token = try await fixture.openTTY()
            let prompting = expectation(description: "waiting for user confirmation")
            var decision: CheckedContinuation<ControlServer.ImagePasteDecision, Never>?
            fixture.server.confirmImagePaste = { _ in
                await withCheckedContinuation {
                    decision = $0
                    prompting.fulfill()
                }
            }
            var reads = 0
            fixture.server.readPasteboardPNG = { reads += 1; return GuestProtocol.pngSignature }
            let pending = Task { try await fixture.paste(token) }
            await fulfillment(of: [prompting], timeout: 1)
            fixture.runtime.setClipboardSync(false)
            fixture.runtime.setClipboardSync(true)
            try XCTUnwrap(decision).resume(returning: .allowSession)
            let cancelled = try await pending.value
            XCTAssertEqual(cancelled.disposition, "cancelled")
            XCTAssertTrue(cancelled.notice?.contains("概览") == true, cancelled.notice ?? "nil")
            XCTAssertEqual(reads, 0)
            XCTAssertTrue(fixture.sent.isEmpty)

            var promptedAgain = false
            fixture.server.confirmImagePaste = { _ in promptedAgain = true; return .cancel }
            let next = try await fixture.paste(token)
            XCTAssertEqual(next.disposition, "cancelled")
            XCTAssertTrue(promptedAgain)
            XCTAssertEqual(reads, 0)
        }
    }

    func testOversizedImageNeverBeginsUploadAndFailedCommitClears() async throws {
        try await withServer { fixture in
            let token = try await fixture.openTTY()
            fixture.server.confirmImagePaste = { _ in .once }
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

    func testOverviewClipboardOptOutRevokesTargetAccountOnlyAndPreservesOtherAccountSession() async throws {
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
        let secondToken = try await fixture.openTTY(for: second, bootID: "boot-second")
        var promptedAccounts: [AccountID] = []
        fixture.server.confirmImagePaste = { rt in
            promptedAccounts.append(rt.id)
            return .allowSession
        }
        fixture.server.readPasteboardPNG = { GuestProtocol.pngSignature }

        let firstInitial = try await fixture.paste(firstToken, account: firstID)
        let secondInitial = try await fixture.paste(secondToken, account: secondID)
        XCTAssertEqual(firstInitial.disposition, "ready")
        XCTAssertEqual(secondInitial.disposition, "ready")
        XCTAssertEqual(promptedAccounts, [firstID, secondID])

        // Overview switch turns off sync for the first account only.
        XCTAssertTrue(first.overview.isEnabled(.clipboardSync))
        XCTAssertTrue(second.overview.isEnabled(.clipboardSync))
        first.setClipboardSync(false)
        XCTAssertFalse(first.clipboardSyncEnabled)
        XCTAssertTrue(second.clipboardSyncEnabled)
        XCTAssertFalse(try store.load(firstID).clipboardSync)
        XCTAssertTrue(try store.load(secondID).clipboardSync)

        // First account paste is refused with guidance to its Overview setting.
        let refused = try await fixture.paste(firstToken, account: firstID)
        XCTAssertEqual(refused.disposition, "cancelled")
        let notice = try XCTUnwrap(refused.notice)
        XCTAssertTrue(notice.contains("该账号概览"), notice)
        XCTAssertTrue(notice.contains("剪贴板同步"), notice)

        // Second account keeps both sync and its existing per-session paste approval (no extra prompt).
        let unaffected = try await fixture.paste(secondToken, account: secondID)
        XCTAssertEqual(unaffected.disposition, "ready")
        XCTAssertEqual(promptedAccounts, [firstID, secondID])

        // Re-enabling first account requires fresh per-session confirmation (prior approval was revoked).
        first.setClipboardSync(true)
        XCTAssertTrue(first.clipboardSyncEnabled)
        let reenabled = try await fixture.paste(firstToken, account: firstID)
        XCTAssertEqual(reenabled.disposition, "ready")
        XCTAssertEqual(promptedAccounts, [firstID, secondID, firstID])
    }

    func testLegacyClipboardMigrationIncompleteDisablesOverviewControlAndRefusesPaste() async throws {
        let root = URL(fileURLWithPath: "/tmp/cch-stage2-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let secrets = MemorySecretStore()
        let store = AccountStore(paths: paths, secrets: secrets)
        try store.prepareDirectories()
        // Legacy global opt-out with an unreadable sibling keeps migration incomplete on startup.
        try store.writeState(GlobalState(clipboardSync: false))
        let goodID = try XCTUnwrap(AccountID("good"))
        try store.save(.init(id: goodID, displayName: "Good", macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 3072,
                             network: .offline, proxy: nil, sharedFolders: [], machineIdB64: "AAAA"))
        let brokenID = try XCTUnwrap(AccountID("broken"))
        try FileManager.default.createDirectory(at: paths.accountDir(brokenID), withIntermediateDirectories: true)

        let model = try AppModel(paths: paths, secrets: secrets)
        model.shutdownControl()
        let rt = try XCTUnwrap(model.runtime(goodID))
        XCTAssertTrue(rt.legacyClipboardDisabled)
        XCTAssertFalse(rt.clipboardSyncEnabled)
        XCTAssertFalse(rt.overview.isEnabled(.clipboardSync))
        XCTAssertEqual(rt.overview.disabledReason(.clipboardSync), OverviewSpec.legacyClipboardMigrationReason)
        rt.setClipboardSync(true)
        XCTAssertFalse(rt.clipboardSyncEnabled)

        let fixture = ImageFixture(model: model, runtimes: [rt])
        defer { fixture.close() }
        try fixture.server.start()
        let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }) {}
        rt.confirmGuestPing(for: instance, body: ["guestd_boot_id": .string("boot-good"),
                                                  "capabilities": .array([.string("clipboard_image")])])
        let token = try await fixture.openTTY(for: rt, bootID: "boot-good")
        let refused = try await fixture.paste(token, account: goodID)
        XCTAssertEqual(refused.disposition, "cancelled")
        let notice = try XCTUnwrap(refused.notice)
        XCTAssertTrue(notice.contains("重启"), notice)
        XCTAssertTrue(notice.contains("概览"), notice)
    }

    func testStoppedAccountOverviewClipboardTogglePersistsWithoutOpeningBrowser() throws {
        try withModel(folders: []) { _, runtime in
            XCTAssertEqual(runtime.vmState, .stopped)
            XCTAssertTrue(runtime.clipboardSyncEnabled)
            XCTAssertTrue(runtime.overview.isEnabled(.clipboardSync))

            runtime.setClipboardSync(false)
            XCTAssertFalse(runtime.clipboardSyncEnabled)
            XCTAssertFalse(try runtime.store.load(runtime.id).clipboardSync)

            runtime.setClipboardSync(true)
            XCTAssertTrue(runtime.clipboardSyncEnabled)
            XCTAssertTrue(try runtime.store.load(runtime.id).clipboardSync)
        }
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

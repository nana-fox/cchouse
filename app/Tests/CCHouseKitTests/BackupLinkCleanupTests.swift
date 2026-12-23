import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

/// Local cleanup after the server confirmed a link is dead, on the real store and client.
final class BackupLinkCleanupTests: XCTestCase {
    private var root: URL!
    private var paths: CCHPaths!
    private var store: AccountStore!
    private var server: LocalBackupLinkServer!
    private let id = AccountID("work")!
    private let machine = "MACH-557"
    private let oldLink = "Old557Link1234567890"
    private let newLink = "New557Link1234567890"
    private let token = "rev_557_old"

    private var secretURL: URL { paths.backupLinkSecret(id) }
    private var deleteCount: Int { server.observedRequests.filter { $0.method == "DELETE" }.count }
    private var revocation: BackupLinkRevocation { .init(accountID: id, machineIDB64: machine, linkID: oldLink) }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch557-\(UUID().uuidString.prefix(8))", isDirectory: true)
        paths = CCHPaths(root: root)
        store = AccountStore(paths: paths)
        try store.prepareDirectories()
        try saveAccount(machine: machine)
        server = LocalBackupLinkServer()
        try server.start()
    }

    override func tearDownWithError() throws {
        server?.stop()
        if let root {
            _ = chflags(secretURL.path, 0)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func saveAccount(machine: String) throws {
        try store.save(AccountConfig(id: id, displayName: "Work", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: machine))
    }

    private func record(_ linkID: String?, machine: String? = nil, pending: Bool = false) -> BackupLinkRecord {
        BackupLinkRecord(
            accountMachineIDB64: machine ?? self.machine,
            active: linkID.map {
                .init(linkID: $0, url: "https://cchouse.app/b/\($0)", revokeToken: token,
                      createdAt: Date(timeIntervalSince1970: 1_700_000_000), expiresAt: Date().addingTimeInterval(86_400))
            },
            activationPending: pending
                ? .init(linkID: "Pending557Link123456", revokeToken: "rev_557_pending", replacesRevokeToken: token,
                        uploadExpiresAt: Date().addingTimeInterval(3600))
                : nil
        )
    }

    private func makeClient() -> BackupLinkClient {
        let client = BackupLinkClient()
        client.baseURLForTesting = server.baseURL
        client.allowsLoopbackHTTPForTesting = true
        return client
    }

    private func clear(_ linkID: String, machine: String? = nil) throws -> BackupLinkClearResult {
        try store.clearRevokedBackupLink(linkID, for: id, expectedMachineIDB64: machine ?? self.machine)
    }

    // MARK: Store

    func testClearIsRepeatableAndKeepsPending() throws {
        XCTAssertEqual(try clear(oldLink), .missing)

        try store.saveBackupLinkRecord(record(oldLink), for: id)
        XCTAssertEqual(try clear(oldLink), .cleared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secretURL.path))
        XCTAssertEqual(try clear(oldLink), .missing)

        try store.saveBackupLinkRecord(record(oldLink, pending: true), for: id)
        XCTAssertEqual(try clear(oldLink), .cleared)
        let bytes = try Data(contentsOf: secretURL)
        let kept = try XCTUnwrap(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: machine))
        XCTAssertNil(kept.active)
        XCTAssertEqual(kept.activationPending?.linkID, "Pending557Link123456")
        XCTAssertEqual(kept.activationPending?.replacesRevokeToken, token)
        XCTAssertEqual(try clear(oldLink), .missing)
        XCTAssertEqual(try Data(contentsOf: secretURL), bytes)
    }

    func testClearLeavesNewerLinkAndRecreatedAccountUntouched() throws {
        try store.saveBackupLinkRecord(record(newLink, pending: true), for: id)
        var bytes = try Data(contentsOf: secretURL)
        XCTAssertEqual(try clear(oldLink), .superseded)
        XCTAssertEqual(try Data(contentsOf: secretURL), bytes)

        try store.delete(id)
        XCTAssertEqual(try clear(newLink), .missing)

        // Same ID, new instance: the machine identity protects the record even when the link ID matches.
        try saveAccount(machine: "MACH-557-NEW")
        try store.saveBackupLinkRecord(record(oldLink, machine: "MACH-557-NEW"), for: id)
        bytes = try Data(contentsOf: secretURL)
        XCTAssertEqual(try clear(oldLink), .superseded)
        XCTAssertEqual(try Data(contentsOf: secretURL), bytes)

        // A leftover of the old instance is not rewritten on behalf of the new one either.
        try BackupLinkStore(paths: paths).writeRaw(record(oldLink), for: id)
        bytes = try Data(contentsOf: secretURL)
        XCTAssertEqual(try clear(oldLink), .superseded)
        XCTAssertEqual(try Data(contentsOf: secretURL), bytes)
    }

    func testReadFailuresThrowAndKeepTheRecord() throws {
        try store.saveBackupLinkRecord(record(oldLink), for: id)
        let bytes = try Data(contentsOf: secretURL)
        XCTAssertEqual(chmod(secretURL.path, 0o000), 0)
        XCTAssertThrowsError(try clear(oldLink))
        XCTAssertEqual(chmod(secretURL.path, 0o600), 0)
        XCTAssertEqual(try Data(contentsOf: secretURL), bytes)

        let damaged = Data("{".utf8)
        try FileOps.writeAtomically(damaged, to: secretURL, mode: 0o600)
        XCTAssertThrowsError(try clear(oldLink))
        XCTAssertEqual(try Data(contentsOf: secretURL), damaged)

        var future = record(oldLink)
        future.version = BackupLinkRecord.currentVersion + 1
        try BackupLinkStore(paths: paths).writeRaw(future, for: id)
        XCTAssertThrowsError(try clear(oldLink))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secretURL.path))
    }

    func testWriteFailuresThrowAndLaterRetrySucceeds() throws {
        for pending in [false, true] {
            try store.saveBackupLinkRecord(record(oldLink, pending: pending), for: id)
            let bytes = try Data(contentsOf: secretURL)
            XCTAssertEqual(chflags(secretURL.path, UInt32(UF_IMMUTABLE)), 0)
            XCTAssertThrowsError(try clear(oldLink))
            XCTAssertEqual(try Data(contentsOf: secretURL), bytes)
            XCTAssertEqual(chflags(secretURL.path, 0), 0)
            XCTAssertEqual(try clear(oldLink), .cleared)
        }
    }

    func testClearHonoursClosedWrites() throws {
        try store.saveBackupLinkRecord(record(oldLink), for: id)
        let bytes = try Data(contentsOf: secretURL)
        store.closeAccountWrites()
        XCTAssertThrowsError(try clear(oldLink)) {
            guard case AccountStore.StoreError.quitting = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertFalse(revocation.clearLocal(store: store))
        XCTAssertEqual(try Data(contentsOf: secretURL), bytes)
    }

    // MARK: Revocation

    func testEveryDefinitiveOutcomeReportsLocalFailureAndRetriesWithoutNetwork() async throws {
        let cases: [(LocalBackupLinkServer.LinkRecord.Status?, String)] = [
            (.active, "链接已撤销。"), (.revoked, "链接已撤销。"), (.expired, "链接已过期或已失效。"),
            (nil, "链接已过期或已失效。"), (.used, BackupLinkError.revokeUsed.userMessage),
        ]
        for (status, notice) in cases {
            server.links.removeAll()
            server.observedRequests.removeAll()
            if let status { server.seedActiveLink(linkID: oldLink, revokeToken: token, payload: Data("x".utf8), status: status) }
            try store.saveBackupLinkRecord(record(oldLink), for: id)
            XCTAssertEqual(chflags(secretURL.path, UInt32(UF_IMMUTABLE)), 0)

            let outcome = await revocation.run(revokeToken: token, client: makeClient(), store: store)
            XCTAssertEqual(outcome, .ended(notice: notice, localCleared: false), notice)
            XCTAssertFalse(revocation.clearLocal(store: store))

            XCTAssertEqual(chflags(secretURL.path, 0), 0)
            XCTAssertTrue(revocation.clearLocal(store: store))
            XCTAssertFalse(FileManager.default.fileExists(atPath: secretURL.path))
            XCTAssertEqual(deleteCount, 1)
        }
    }

    func testUnconfirmedOutcomesNeverClear() async throws {
        server.seedActiveLink(linkID: oldLink, revokeToken: token, payload: Data("x".utf8))
        try store.saveBackupLinkRecord(record(oldLink), for: id)
        let bytes = try Data(contentsOf: secretURL)
        let failed = BackupLinkRevocation.Outcome.failed(BackupLinkError.revokeFailed(category: "any").userMessage)

        // 410 here carries an unknown error code.
        for status in [410, 429, 503] {
            server.forceStatusOnRevoke = status
            let outcome = await revocation.run(revokeToken: token, client: makeClient(), store: store)
            XCTAssertEqual(outcome, failed, "\(status)")
        }
        server.forceStatusOnRevoke = nil
        let badToken = await revocation.run(revokeToken: "rev_wrong", client: makeClient(), store: store)
        XCTAssertEqual(badToken, failed)
        XCTAssertEqual(try Data(contentsOf: secretURL), bytes)
    }

    func testUnconfirmedPendingBlocksRevokeAndKeepsTheRecord() async throws {
        try store.saveBackupLinkRecord(record(oldLink, pending: true), for: id)
        let bytes = try Data(contentsOf: secretURL)
        server.forceStatusOnComplete = 503
        let outcome = await revocation.run(revokeToken: token, client: makeClient(), store: store)
        XCTAssertEqual(outcome, .failed(BackupLinkError.activationUnconfirmed.userMessage))
        XCTAssertEqual(deleteCount, 0)
        XCTAssertEqual(try Data(contentsOf: secretURL), bytes)
    }

    func testUnreadableRecordBeforeRevokeSendsNothingAndSaysSo() async throws {
        try store.saveBackupLinkRecord(record(oldLink), for: id)
        XCTAssertEqual(chmod(secretURL.path, 0o000), 0)
        let outcome = await revocation.run(revokeToken: token, client: makeClient(), store: store)
        XCTAssertEqual(outcome, .failed(BackupLinkRevocation.recordUnreadable))
        XCTAssertTrue(server.observedRequests.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secretURL.path))
    }

    func testLateResponseKeepsWhatWasWrittenWhileItWasInFlight() async throws {
        let store = self.store!, id = self.id

        // A new link replaced the old one.
        server.seedActiveLink(linkID: oldLink, revokeToken: token, payload: Data("x".utf8))
        try store.saveBackupLinkRecord(record(oldLink), for: id)
        let replaced = record(newLink)
        server.revokeHook = { try? store.saveBackupLinkRecord(replaced, for: id) }
        var outcome = await revocation.run(revokeToken: token, client: makeClient(), store: store)
        XCTAssertEqual(outcome, .ended(notice: "链接已撤销。", localCleared: true))
        XCTAssertEqual(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: machine)?.active?.linkID, newLink)

        // A new upload is waiting for confirmation.
        server.revokeHook = nil
        server.seedActiveLink(linkID: oldLink, revokeToken: token, payload: Data("x".utf8))
        try store.saveBackupLinkRecord(record(oldLink), for: id)
        let uploading = record(oldLink, pending: true)
        server.revokeHook = { try? store.saveBackupLinkRecord(uploading, for: id) }
        outcome = await revocation.run(revokeToken: token, client: makeClient(), store: store)
        XCTAssertEqual(outcome, .ended(notice: "链接已撤销。", localCleared: true))
        let kept = store.loadBackupLinkRecord(for: id, expectedMachineIDB64: machine)
        XCTAssertNil(kept?.active)
        XCTAssertEqual(kept?.activationPending?.linkID, "Pending557Link123456")
    }

    // MARK: After closing the sheet or restarting

    func testRestartKeepsTheLeftoverUntilReplacementOrExpiry() async throws {
        server.seedActiveLink(linkID: oldLink, revokeToken: token, payload: Data("x".utf8))
        try store.saveBackupLinkRecord(record(oldLink), for: id)
        XCTAssertEqual(chflags(secretURL.path, UInt32(UF_IMMUTABLE)), 0)
        let outcome = await revocation.run(revokeToken: token, client: makeClient(), store: store)
        XCTAssertEqual(outcome, .ended(notice: "链接已撤销。", localCleared: false))
        XCTAssertEqual(chflags(secretURL.path, 0), 0)

        // Startup does not guess that an unexpired record is dead.
        let reopened = AccountStore(paths: paths)
        reopened.cleanBackupStaging()
        XCTAssertEqual(reopened.loadBackupLinkRecord(for: id, expectedMachineIDB64: machine)?.active?.linkID, oldLink)

        // The next link still names the old token. Marking the old link active again makes that visible.
        server.links[oldLink]?.status = .active
        server.requireValidReplacesToken = true
        let file = root.appendingPathComponent("next.cchbackup")
        try Data(repeating: 7, count: 4096).write(to: file)
        let receipt = try await makeClient().uploadAndActivate(
            fileURL: file, accountID: id, accountMachineIDB64: machine, store: reopened, onProgress: { _, _ in }
        )
        XCTAssertEqual(server.links[oldLink]?.status, .revoked, "the replacement was skipped")

        // A retry left over from the old sheet cannot remove the new link.
        XCTAssertTrue(revocation.clearLocal(store: reopened))
        XCTAssertEqual(reopened.loadBackupLinkRecord(for: id, expectedMachineIDB64: machine)?.active?.linkID, receipt.linkID)

        // Without a new link, the leftover goes away once it expires.
        try reopened.saveBackupLinkRecord(record(oldLink), for: id)
        BackupLinkStore(paths: paths).sweepExpired(now: Date().addingTimeInterval(2 * 86_400))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secretURL.path))
    }

    func testRevokingALeftoverUnknownToTheServerUnblocksTheNextLink() async throws {
        // The server no longer knows the old link, so a replacement naming its token is refused.
        try store.saveBackupLinkRecord(record(oldLink), for: id)
        server.requireValidReplacesToken = true
        let file = root.appendingPathComponent("next.cchbackup")
        try Data(repeating: 7, count: 4096).write(to: file)
        do {
            _ = try await makeClient().uploadAndActivate(
                fileURL: file, accountID: id, accountMachineIDB64: machine, store: store, onProgress: { _, _ in }
            )
            XCTFail("the unknown token was accepted")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }

        let snapshot = try XCTUnwrap(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: machine))
        XCTAssertEqual(snapshot.active?.linkID, oldLink)
        XCTAssertNil(snapshot.activationPending)
        let outcome = await revocation.run(revokeToken: token, snapshot: snapshot, client: makeClient(), store: store)
        XCTAssertEqual(outcome, .ended(notice: "链接已过期或已失效。", localCleared: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secretURL.path))

        let receipt = try await makeClient().uploadAndActivate(
            fileURL: file, accountID: id, accountMachineIDB64: machine, store: store, onProgress: { _, _ in }
        )
        XCTAssertEqual(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: machine)?.active?.linkID, receipt.linkID)
    }

    func testChangedOrUnreadableLeftoverSendsNothing() async throws {
        try store.saveBackupLinkRecord(record(oldLink), for: id)
        let snapshot = try XCTUnwrap(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: machine))

        for changed in [record(newLink), record(oldLink, pending: true)] {
            try store.saveBackupLinkRecord(changed, for: id)
            let bytes = try Data(contentsOf: secretURL)
            let outcome = await revocation.run(revokeToken: token, snapshot: snapshot, client: makeClient(), store: store)
            XCTAssertEqual(outcome, .failed(BackupLinkRevocation.recordChanged))
            XCTAssertEqual(try Data(contentsOf: secretURL), bytes)
        }

        XCTAssertEqual(chmod(secretURL.path, 0o000), 0)
        let unreadable = await revocation.run(revokeToken: token, snapshot: snapshot, client: makeClient(), store: store)
        XCTAssertEqual(unreadable, .failed(BackupLinkRevocation.recordUnreadable))
        XCTAssertEqual(chmod(secretURL.path, 0o600), 0)

        // Same ID, new instance.
        try store.delete(id)
        try saveAccount(machine: "MACH-557-NEW")
        try store.saveBackupLinkRecord(record(oldLink, machine: "MACH-557-NEW"), for: id)
        let recreated = await revocation.run(revokeToken: token, snapshot: snapshot, client: makeClient(), store: store)
        XCTAssertEqual(recreated, .failed(BackupLinkRevocation.recordChanged))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secretURL.path))
        XCTAssertTrue(server.observedRequests.isEmpty)
    }

    func testLeftoverOfADeletedAccountSendsNothingAfterRecreation() async throws {
        server.seedActiveLink(linkID: oldLink, revokeToken: token, payload: Data("x".utf8))
        try store.saveBackupLinkRecord(record(oldLink), for: id)
        let snapshot = try XCTUnwrap(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: machine))
        let bytes = try Data(contentsOf: secretURL)

        // The account is gone but its record could not be removed; the same ID is then created again.
        XCTAssertEqual(chflags(secretURL.path, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertThrowsError(try store.delete(id)) {
            guard case AccountStore.StoreError.deleteCleanup = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(chflags(secretURL.path, 0), 0)
        try saveAccount(machine: "MACH-557-NEW")

        // The record still equals the snapshot; only the current config tells them apart.
        XCTAssertEqual(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: machine), snapshot)
        let recreated = await revocation.run(revokeToken: token, snapshot: snapshot, client: makeClient(), store: store)
        XCTAssertEqual(recreated, .failed(BackupLinkRevocation.recordChanged))

        // An unreadable config cannot confirm the instance either.
        XCTAssertEqual(chmod(paths.configFile(id).path, 0o000), 0)
        let unconfirmed = await revocation.run(revokeToken: token, snapshot: snapshot, client: makeClient(), store: store)
        XCTAssertEqual(unconfirmed, .failed(BackupLinkRevocation.recordUnreadable))

        XCTAssertTrue(server.observedRequests.isEmpty)
        XCTAssertEqual(server.links[oldLink]?.status, .active)
        XCTAssertEqual(try Data(contentsOf: secretURL), bytes)
    }
}

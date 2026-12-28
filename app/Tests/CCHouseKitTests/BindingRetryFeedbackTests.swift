import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class BindingRetryFeedbackTests: XCTestCase {
    func testSamePathToggleBackInvalidatesManualRetryEvenAfterChangingBack() throws {
        try checkInvalidatedRetry { rt in
            let enabled = rt.config.samePath
            try rt.setSamePath(!enabled)
            try rt.setSamePath(enabled)
            XCTAssertEqual(rt.config.samePath, enabled)
        }
    }

    func testOverviewSamePathChangeInvalidatesManualRetry() throws {
        try checkInvalidatedRetry { rt in
            // The browser hides its controls while disconnected. Overview remains usable.
            XCTAssertTrue(rt.overview.isEnabled(.samePath))
            try rt.setSamePath(!rt.config.samePath)
        }
    }

    func testDiskOnlyConfigChangeInvalidatesManualRetry() throws {
        try withRollback { model, rt in
            var changed = rt.config
            changed.samePath.toggle()
            try model.store.save(changed)
            rt.reconnectNow()
            XCTAssertEqual(model.toast?.message, "环境设置已变化，请重新绑定网络，或将此环境关机后再启动。")
            XCTAssertFalse(rt.hostRevocation.netGate.acceptsTraffic)
        }
    }

    func testUnchangedProofAllowsOnlyManualRetryOnTheSameVM() throws {
        try withRollback { model, rt in
            let gate = rt.hostRevocation.netGate
            let revoked = gate.current
            XCTAssertEqual(rt.networkNotice(), .settings)
            rt.reconnectNow(userInitiated: false)
            XCTAssertFalse(gate.acceptsTraffic)
            XCTAssertEqual(gate.current, revoked)
            XCTAssertNil(model.toast)
            rt.reconnectNow()
            XCTAssertTrue(gate.acceptsTraffic)
            XCTAssertGreaterThan(gate.current, revoked, "manual retry must reopen NetGate at a fresh generation")
            XCTAssertNil(rt.bindingRetry, "bindingRetry proof must be consumed on manual resume")
            XCTAssertEqual(rt.retryCount, 0, "zero-failure binding rollback resume must not fabricate retryCount")
            XCTAssertNil(model.toast)
        }
    }

    private func checkInvalidatedRetry(_ change: (AccountRuntime) throws -> Void) throws {
        try withRollback { model, rt in
            let gate = rt.hostRevocation.netGate
            let revoked = gate.current
            let previous = rt.config.generation
            try change(rt)
            XCTAssertGreaterThan(rt.config.generation, previous)
            XCTAssertEqual(try model.store.load(rt.id), rt.config)

            rt.reconnectNow(userInitiated: false)
            XCTAssertNil(model.toast)
            XCTAssertFalse(gate.acceptsTraffic)
            rt.reconnectNow()
            XCTAssertEqual(model.toast?.message, "环境设置已变化，请重新绑定网络，或将此环境关机后再启动。")
            XCTAssertEqual(rt.retryCount, 0)
            XCTAssertTrue(rt.showsDisconnect)
            XCTAssertFalse(gate.acceptsTraffic)
            XCTAssertEqual(gate.current, revoked)
            XCTAssertThrowsError(try gate.admit(revoked))
        }
    }

    private func withRollback(_ test: (AppModel, AccountRuntime) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/tmp/cch-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let secrets = MemorySecretStore()
        let store = AccountStore(paths: paths, secrets: secrets)
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("retry"))
        let original = ProxySecret(exit: "socks5://192.0.2.1:1080")
        let node = try NodeURI.parse(original.exit).get()
        let config = try store.save(AccountConfig(id: id, displayName: "Retry", macAddress: "02:11:22:33:44:57",
                                                  cpus: 2, memoryMiB: 2048, network: .fixedNode,
                                                  proxy: AccountStore.proxyBlock(id: id, node: node, secret: original),
                                                  machineIdB64: "AAAA"))
        try secrets.save(original, for: id)
        let model = try AppModel(paths: paths, secrets: secrets)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let vm = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: vm, desktopReady: true)

        // Fail the prepared journal write after staging the replacement, before commit.
        let journal = paths.accountsDir.appendingPathComponent(".txn/retry/op.json").path
        var rolledBack = false
        model.store.diskCheckpoint = { point in
            if point == "node.secret" { XCTAssertEqual(chflags(journal, UInt32(UF_IMMUTABLE)), 0) }
            if point == "node.rollbackSecret" {
                XCTAssertEqual(chflags(journal, 0), 0)
                rolledBack = true
            }
        }
        defer { chflags(journal, 0) }
        let next = ProxySecret(exit: "socks5://198.51.100.2:1080")
        XCTAssertThrowsError(try rt.applyNewNode(secret: next, node: NodeURI.parse(next.exit).get(), probe: nil))
        XCTAssertTrue(rolledBack)
        XCTAssertFalse(model.store.bindingPending(id))
        XCTAssertEqual(try model.store.load(id), config)
        XCTAssertTrue(try secrets.load(id) == original)
        XCTAssertTrue(rt.showsDisconnect)
        XCTAssertFalse(rt.hostRevocation.netGate.acceptsTraffic)
        try test(model, rt)
    }
}

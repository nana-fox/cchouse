import CCHCore
import CryptoKit
import XCTest
@testable import CCHouseKit

@MainActor
final class AccountSafetyTests: XCTestCase {
    private let id = AccountID("safety")!

    private func fixture() throws -> AccountStore {
        let root = URL(fileURLWithPath: "/tmp/cch-safety-\(UUID().uuidString.prefix(8))")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: FileSecretStore(root: root))
        try store.prepareDirectories()
        return store
    }

    private func config(_ network: NetworkMode, version: String? = nil) -> AccountConfig {
        AccountConfig(id: id, displayName: "安全测试", macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
                      network: network,
                      proxy: network == .fixedNode ? .init(mode: "single", proto: "socks5", endpointLabel: "fixture", keychainRef: "fixture") : nil,
                      createdAt: Date(timeIntervalSince1970: 0), machineIdB64: "AAAA",
                      guestCapabilities: BaseManifest.required, baseVersion: version)
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func installBase(_ store: AccountStore, disk: String, efi: String, version: String) throws {
        let diskBytes = Data(disk.utf8), efiBytes = Data(efi.utf8)
        try diskBytes.write(to: store.paths.baseDisk)
        try efiBytes.write(to: store.paths.baseEFI)
        let manifest: [String: Any] = [
            "version": version, "capabilities": BaseManifest.required.map(\.rawValue),
            "disk": ["sha256": digest(diskBytes)], "efi": ["sha256": digest(efiBytes)],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: store.paths.baseManifest)
    }

    func testInterruptedFixedNodeBindingRecoversBeforeNormalLoad() throws {
        let store = try fixture()
        try store.save(config(.hostDirect))
        let original = try Data(contentsOf: store.paths.configFile(id))
        let target = try config(.fixedNode).encoded()
        let marker = store.paths.accountDir(id).appendingPathComponent(".fixed-node-binding.json")
        let intent: [String: Any] = ["original": original.base64EncodedString(), "target": target.base64EncodedString(), "ready": true]
        try JSONSerialization.data(withJSONObject: intent).write(to: marker)
        try store.secrets.save(ProxySecret(exit: "socks5://192.0.2.1:1080"), for: id)
        try Data("fixed_node\n".utf8).write(to: store.paths.fixedNodeLock(id))

        let relaunched = AccountStore(paths: store.paths, secrets: FileSecretStore(root: store.paths.root))
        _ = relaunched.recoverInterruptedUpgrades()
        XCTAssertEqual(try relaunched.load(id).network, .fixedNode)
        XCTAssertTrue(relaunched.isFixedNodeLocked(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testBindingRecoversAtEachDurableCheckpoint() throws {
        enum ForcedExit: Error { case synthetic }
        for previous in [NetworkMode.hostDirect, .offline] {
            for checkpoint in AccountStore.BindingCheckpoint.allCases {
                let store = try fixture()
                try store.save(config(previous))
                let target = config(.fixedNode)
                let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
                XCTAssertThrowsError(try store.bindFixedNode(target, secret: secret) {
                    if $0 == checkpoint { throw ForcedExit.synthetic }
                })
                let relaunched = AccountStore(paths: store.paths, secrets: FileSecretStore(root: store.paths.root))
                XCTAssertThrowsError(try relaunched.load(id), "pending binding must never boot")
                XCTAssertEqual(relaunched.recoverInterruptedUpgrades().bindingRecovered, [id])
                let loaded = try relaunched.load(id)
                let rollsForward = checkpoint != .intentWritten && checkpoint != .secretWritten
                XCTAssertEqual(loaded.network, rollsForward ? .fixedNode : previous)
                XCTAssertEqual(relaunched.isFixedNodeLocked(id), rollsForward)
                XCTAssertEqual(try relaunched.secrets.load(id) != nil, rollsForward)
                XCTAssertFalse(relaunched.bindingPending(id))
                XCTAssertTrue(relaunched.recoverInterruptedUpgrades().bindingRecovered.isEmpty)
            }
        }
    }

    func testRestartThenResetInterleaveDoesNotRunAnotherStopCallback() throws {
        let store = try fixture()
        try store.save(config(.offline))
        let rt = AccountRuntime(config: try store.load(id), store: store)
        var waiting: (() -> Void)?
        var steps: [String] = []
        XCTAssertTrue(rt.runStoppedOperation(.restart, requestStop: { finished in
            waiting = finished
            steps.append("old VM stopping")
        }, onFailure: { XCTFail("\($0)") }) { _ in steps.append("restart VM starting") })
        let restart = try XCTUnwrap(rt.operation)
        XCTAssertFalse(rt.runStoppedOperation(.reset, requestStop: { _ in
            XCTFail("reset must not queue a second stop callback")
        }, onFailure: { XCTFail("\($0)") }) { _ in XCTFail("reset must not touch the disk") })
        XCTAssertNil(rt.beginOperation(.upgrade))
        XCTAssertNil(rt.beginOperation(.bind))
        let oldStop = try XCTUnwrap(waiting)
        oldStop()
        oldStop() // even a repeated acknowledgement can run the restart action only once
        XCTAssertEqual(steps, ["old VM stopping", "restart VM starting"])
        XCTAssertNil(rt.beginOperation(.reset), "restart still owns the account until its VM reports readiness")
        let oldVM = UUID(), newVM = UUID()
        XCTAssertFalse(AccountRuntime.acceptsReadyVM(oldVM, current: newVM, state: .running))
        XCTAssertFalse(AccountRuntime.acceptsReadyVM(newVM, current: newVM, state: .starting))
        XCTAssertTrue(AccountRuntime.acceptsReadyVM(newVM, current: newVM, state: .running))
        rt.finishOperation(restart)
        let reset = try XCTUnwrap(rt.beginOperation(.reset))
        oldStop()
        rt.finishOperation(restart)
        XCTAssertEqual(rt.operation, reset)
        XCTAssertEqual(steps, ["old VM stopping", "restart VM starting"])
    }

    func testDestructiveCallbacksUseOneOwnerAndVMScopedReadiness() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit").standardizedFileURL
        let runtime = try String(contentsOf: dir.appendingPathComponent("AccountRuntime.swift"), encoding: .utf8)
        let model = try String(contentsOf: dir.appendingPathComponent("AppModel.swift"), encoding: .utf8)
        XCTAssertTrue(runtime.contains("beginOperation("))
        XCTAssertTrue(runtime.contains("requireStopped("))
        XCTAssertTrue(runtime.contains("readyVM"))
        XCTAssertTrue(model.contains("runStoppedOperation("))
    }

    func testChangedEFIWithSameDiskDoesNotUseTheApprovedTarget() throws {
        let store = try fixture()
        try store.save(config(.offline, version: "13.20260101.1200"))
        try Data("original account disk".utf8).write(to: store.paths.disk(id))
        try installBase(store, disk: "new disk", efi: "efi A", version: "13.20260102.1200")
        let approved = try store.upgradeTarget(for: id)
        for (efi, version) in [("efi B", "13.20260102.1200"), ("efi A", "13.20260103.1200")] {
            try installBase(store, disk: "new disk", efi: efi, version: version)
            XCTAssertThrowsError(try store.beginUpgrade(id, confirmedTarget: approved)) {
                guard case AccountStore.StoreError.upgradeTargetChanged = $0 else { return XCTFail("\($0)") }
            }
        }
        XCTAssertEqual(try String(contentsOf: store.paths.disk(id), encoding: .utf8), "original account disk")
        XCTAssertNil(store.upgradeState(id))
    }

    func testUpgradeDialogReusesTheTargetItShowedBeforeBackgroundInstall() throws {
        let store = try fixture()
        try store.save(config(.offline, version: "13.20260101.1200"))
        try Data("account disk".utf8).write(to: store.paths.disk(id))
        try installBase(store, disk: "base A", efi: "efi A", version: "13.20260102.1200")
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        model.presentUpgradeConfirmation(rt)
        guard case .upgrade(_, let displayed)? = model.dialog else { return XCTFail("missing confirmation target") }
        try installBase(store, disk: "base B", efi: "efi B", version: "13.20260103.1200")
        model.refreshBase()
        model.upgrade(rt, confirmedTarget: displayed)
        guard case .error(let message)? = model.dialog else { return XCTFail("obsolete confirmation should be refused") }
        XCTAssertTrue(message.contains("重新打开升级确认"))
        XCTAssertNil(rt.operation)
        XCTAssertEqual(try String(contentsOf: store.paths.disk(id), encoding: .utf8), "account disk")
    }

    func testLegacyRollbackWithoutEvidencePreservesFilesAndOffersRecovery() throws {
        let store = try fixture()
        let original = config(.offline, version: "13.20260101.1200")
        try store.save(original)
        try Data("unknown live disk".utf8).write(to: store.paths.disk(id))
        try Data("live EFI".utf8).write(to: store.paths.efi(id))
        try installBase(store, disk: "new disk", efi: "new EFI", version: "13.20260102.1200")
        let journal = store.upgradeOld(id)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        try original.encoded().write(to: journal.appendingPathComponent("config.json"))
        let marker = journal.appendingPathComponent("state")
        try Data("swapped\n".utf8).write(to: marker)
        // The current config predates the swapped mark: equality cannot show it was restored.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -20)],
                                             ofItemAtPath: store.paths.configFile(id).path)
        let before = try Data(contentsOf: store.paths.disk(id))
        let model = try AppModel(paths: store.paths)
        defer { model.shutdownControl() }
        XCTAssertNil(model.selected)
        guard case .recoveryError(let message)? = model.dialog else { return XCTFail("missing recovery action") }
        XCTAssertTrue(message.contains("复制整个账号目录"))
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testLegacyRollbackWithDurableOldConfigOnlyNeedsCleanup() throws {
        let store = try fixture()
        let original = config(.offline, version: "13.20260101.1200")
        try store.save(original)
        try Data("restored writable account disk".utf8).write(to: store.paths.disk(id))
        try Data("restored EFI".utf8).write(to: store.paths.efi(id))
        try installBase(store, disk: "new disk", efi: "new EFI", version: "13.20260102.1200")

        let journal = store.upgradeOld(id)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        try original.encoded().write(to: journal.appendingPathComponent("config.json"))
        let marker = journal.appendingPathComponent("state")
        try Data("swapped\n".utf8).write(to: marker)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -20)], ofItemAtPath: marker.path)

        let before = try Data(contentsOf: store.paths.disk(id))
        let relaunched = AccountStore(paths: store.paths)
        XCTAssertEqual(relaunched.recoverInterruptedUpgrades().rolledBack, [id])
        XCTAssertEqual(try relaunched.load(id).baseVersion, original.baseVersion)
        XCTAssertEqual(try Data(contentsOf: store.paths.disk(id)), before)
        XCTAssertNil(relaunched.upgradeState(id))
    }
}

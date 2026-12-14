import AppKit
import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

@MainActor
final class AccountRenameTests: XCTestCase {
    private func makeFixture() throws -> (AppModel, URL) {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-rename-\(UUID().uuidString.prefix(8))")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: FileSecretStore(root: root))
        try store.prepareDirectories()
        let model = try AppModel(paths: paths, secrets: FileSecretStore(root: root))
        addTeardownBlock { MainActor.assumeIsolated { model.shutdownControl() } }
        return (model, root)
    }

    @discardableResult
    private func seedAccount(
        in store: AccountStore,
        id rawID: String,
        displayName: String,
        network: NetworkMode = .offline,
        pendingBinding: Bool = false,
        secret: ProxySecret? = nil
    ) throws -> AccountConfig {
        let id = try XCTUnwrap(AccountID(rawID))
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        let proxy: AccountConfig.Proxy?
        if network == .fixedNode {
            proxy = pendingBinding
                ? .pendingBinding(for: id)
                : .init(mode: "single", proto: "socks5", endpointLabel: "198.51.100.1:1080",
                        keychainRef: AccountConfig.keychainRef(for: id))
        } else {
            proxy = nil
        }
        let config = AccountConfig(
            id: id,
            displayName: displayName,
            macAddress: "02:11:22:33:44:55",
            cpus: 2,
            memoryMiB: 2048,
            network: network,
            proxy: proxy,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            machineIdB64: "AAAA"
        )
        let saved = try store.save(config)
        if let secret {
            try store.secrets.save(secret, for: id)
        }
        return saved
    }

    private func sendControlRequest(_ request: ControlRequest, to socketPath: String) async throws -> ControlResponse.Parsed {
        let data: Data = try await Task.detached(priority: .userInitiated) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { close(fd) }
            guard var addr = ControlServer.address(socketPath) else { throw POSIXError(.EINVAL) }
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED) }
            let payload = request.line()
            _ = payload.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress!, raw.count)
            }
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 { break }
                data.append(contentsOf: buf[0..<n])
                if data.contains(0x0A) { break }
            }
            return data
        }.value
        return try XCTUnwrap(ControlResponse.parse(data))
    }

    func testRenameUpdatesDisplayNameAndPreservesIdentityAndArtifacts() throws {
        let (model, root) = try makeFixture()
        let secret = ProxySecret(exit: "socks5://198.51.100.1:1080")
        let initial = try seedAccount(in: model.store, id: "work-01", displayName: "账号 1",
                                      network: .fixedNode, secret: secret)
        let id = initial.id
        let accountDir = model.store.paths.accountDir(id)
        let pluginsFile = accountDir.appendingPathComponent("plugins.json")
        let pluginsBytes = Data(#"{"plugins":{}}"#.utf8)
        try pluginsBytes.write(to: pluginsFile)
        try Data("disk".utf8).write(to: model.store.paths.disk(id))
        try DesktopAppRegistration.recordFreshClone(in: accountDir, root: root)
        let regBefore = try DesktopAppRegistration.read(in: accountDir, root: root)

        let rt = model.added(initial)
        try model.setDefaultAccount(rt)
        let copiedCommandBefore = rt.id.cliAttachCommand

        let renamed = try model.renameAccount(rt, to: "  客户工作号  ")

        XCTAssertEqual(renamed.displayName, "客户工作号")
        XCTAssertEqual(rt.config.displayName, "客户工作号")
        XCTAssertEqual(renamed.generation, initial.generation + 1)

        let onDisk = try model.store.load(id)
        XCTAssertEqual(onDisk, renamed)
        XCTAssertEqual(onDisk.id, initial.id)
        XCTAssertEqual(rt.id.cliAttachCommand, copiedCommandBefore)
        XCTAssertEqual(onDisk.network, .fixedNode)
        XCTAssertEqual(onDisk.proxy, initial.proxy)
        XCTAssertEqual(onDisk.proxy?.keychainRef, AccountConfig.keychainRef(for: id))
        XCTAssertEqual(onDisk.macAddress, initial.macAddress)
        XCTAssertEqual(onDisk.machineIdB64, initial.machineIdB64)
        XCTAssertTrue(model.store.isFixedNodeLocked(id))
        XCTAssertEqual(try model.store.secrets.load(id), secret)
        XCTAssertEqual(model.store.loadState().defaultAccount, id)
        XCTAssertEqual(model.global.defaultAccount, id)
        XCTAssertEqual(model.selectedID, id)
        XCTAssertEqual(try Data(contentsOf: pluginsFile), pluginsBytes)
        XCTAssertEqual(try DesktopAppRegistration.read(in: accountDir, root: root), regBefore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: accountDir.path))
    }

    func testRenameRejectsEmptyWhitespaceAndOverlongNames() throws {
        let (model, _) = try makeFixture()
        let initial = try seedAccount(in: model.store, id: "acct-1", displayName: "原始名称")
        let rt = model.added(initial)

        for blank in ["", " ", "   \n\t  "] {
            XCTAssertThrowsError(try model.renameAccount(rt, to: blank)) { error in
                guard case AccountStore.StoreError.emptyDisplayName = error else {
                    return XCTFail("Expected emptyDisplayName for \(blank.debugDescription), got \(error)")
                }
            }
            XCTAssertEqual(rt.config.displayName, "原始名称")
            XCTAssertEqual(try model.store.load(initial.id).displayName, "原始名称")
            XCTAssertEqual(try model.store.load(initial.id).generation, initial.generation)
        }

        let tooLong = String(repeating: "名", count: 41)
        XCTAssertThrowsError(try model.renameAccount(rt, to: tooLong)) { error in
            guard case AccountStore.StoreError.displayNameTooLong(40) = error else {
                return XCTFail("Expected displayNameTooLong(40), got \(error)")
            }
        }
        XCTAssertEqual(rt.config.displayName, "原始名称")

        let maxLen = String(repeating: "名", count: 40)
        XCTAssertEqual(try model.renameAccount(rt, to: maxLen).displayName, maxLen)
    }

    func testRenameRejectsDuplicateNameCaseInsensitiveAndAllowsSelfCaseChange() throws {
        let (model, _) = try makeFixture()
        let a = try seedAccount(in: model.store, id: "acct-a", displayName: "Work")
        let b = try seedAccount(in: model.store, id: "acct-b", displayName: "个人号")
        let rtA = model.added(a)
        let rtB = model.added(b)

        for duplicate in ["个人号", "  个人号  "] {
            XCTAssertThrowsError(try model.renameAccount(rtA, to: duplicate)) { error in
                guard case AccountStore.StoreError.duplicateDisplayName("个人号") = error else {
                    return XCTFail("Expected duplicateDisplayName, got \(error)")
                }
            }
            XCTAssertEqual(rtA.config.displayName, "Work")
            XCTAssertEqual(try model.store.load(a.id).displayName, "Work")
        }

        for duplicate in ["work", "WORK", "  wOrK "] {
            XCTAssertThrowsError(try model.renameAccount(rtB, to: duplicate)) { error in
                guard case AccountStore.StoreError.duplicateDisplayName = error else {
                    return XCTFail("Expected duplicateDisplayName for \(duplicate), got \(error)")
                }
            }
            XCTAssertEqual(rtB.config.displayName, "个人号")
        }

        // Changing casing on the same account is allowed.
        let recased = try model.renameAccount(rtA, to: "work")
        XCTAssertEqual(recased.displayName, "work")
        XCTAssertEqual(try model.store.load(a.id).displayName, "work")

        // Renaming to the exact same trimmed name is a clean no-op without bumping generation.
        let gen = recased.generation
        let same = try model.renameAccount(rtA, to: "  work  ")
        XCTAssertEqual(same.displayName, "work")
        XCTAssertEqual(same.generation, gen)
    }

    func testRenameRejectsStaleWriteAndConcurrentModification() throws {
        let (model, _) = try makeFixture()
        let initial = try seedAccount(in: model.store, id: "stale-acct", displayName: "旧名称")
        let rt = model.added(initial)

        // 1. Concurrent save bumps generation on disk -> stale snapshot is rejected.
        var newer = initial
        newer.clipboardSync = false
        let committedNewer = try model.store.save(newer)
        XCTAssertEqual(committedNewer.generation, initial.generation + 1)

        XCTAssertThrowsError(try model.store.rename(initial, to: "过期写入")) { error in
            guard case AccountStore.StoreError.staleConfig(initial.id) = error else {
                return XCTFail("Expected staleConfig, got \(error)")
            }
        }
        XCTAssertThrowsError(try model.renameAccount(rt, to: "过期写入")) { error in
            guard case AccountStore.StoreError.staleConfig(initial.id) = error else {
                return XCTFail("Expected staleConfig, got \(error)")
            }
        }
        XCTAssertEqual(try model.store.load(initial.id).displayName, "旧名称")
        XCTAssertEqual(try model.store.load(initial.id).clipboardSync, false)
        XCTAssertEqual(rt.config.displayName, "旧名称")

        // 2. External modification on disk without bumping generation is also rejected as stale.
        var externallyEdited = committedNewer
        externallyEdited.displayName = "外部改动"
        try FileOps.writeAtomically(externallyEdited.encoded(), to: model.store.paths.configFile(initial.id), mode: 0o600)
        XCTAssertThrowsError(try model.store.rename(committedNewer, to: "覆盖外部改动")) { error in
            guard case AccountStore.StoreError.staleConfig(initial.id) = error else {
                return XCTFail("Expected staleConfig on external edit, got \(error)")
            }
        }
        XCTAssertEqual(try model.store.load(initial.id).displayName, "外部改动")

        // 3. Active transaction permit blocks rename.
        let fresh = try model.store.load(initial.id)
        let permit = try XCTUnwrap(model.store.reserve(.reset, for: initial.id))
        XCTAssertThrowsError(try model.store.rename(fresh, to: "冲突改名")) { error in
            guard case AccountStore.StoreError.transactionPending(initial.id) = error else {
                return XCTFail("Expected transactionPending, got \(error)")
            }
        }
        model.store.release(permit)

        // 4. Deleted account rejects rename with notFound.
        try FileManager.default.removeItem(at: model.store.paths.accountDir(initial.id))
        XCTAssertThrowsError(try model.store.rename(fresh, to: "已删账号")) { error in
            guard case AccountStore.StoreError.notFound(initial.id) = error else {
                return XCTFail("Expected notFound, got \(error)")
            }
        }
    }

    private final class UnsafeBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    func testConcurrentRenamesToSameNameAllowAtMostOneWinner() throws {
        let (model, _) = try makeFixture()
        let first = try seedAccount(in: model.store, id: "race-a", displayName: "账号 A")
        let second = try seedAccount(in: model.store, id: "race-b", displayName: "账号 B")
        let storeBox = UnsafeBox(model.store)
        let group = DispatchGroup()
        let lock = NSLock()
        let outcomesBox = UnsafeBox(NSMutableArray())

        for config in [first, second] {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try storeBox.value.rename(config, to: "共同目标") }
                lock.withLock { outcomesBox.value.add(result) }
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)

        let outcomes = outcomesBox.value.compactMap { $0 as? Result<AccountConfig, Error> }
        let successes = outcomes.compactMap { try? $0.get() }
        let failures = outcomes.compactMap { result -> Error? in
            if case .failure(let error) = result { return error }
            return nil
        }
        XCTAssertEqual(successes.count, 1)
        XCTAssertEqual(failures.count, 1)
        guard case AccountStore.StoreError.duplicateDisplayName("共同目标") = failures[0] else {
            return XCTFail("Expected duplicateDisplayName, got \(failures[0])")
        }
        let diskNames = Set([try model.store.load(first.id).displayName, try model.store.load(second.id).displayName])
        XCTAssertEqual(diskNames.count, 2)
        XCTAssertTrue(diskNames.contains("共同目标"))
    }

    func testRenamePreservesOriginalNameWhenDiskWriteFails() throws {
        guard geteuid() != 0 else { throw XCTSkip("Root bypasses directory write permissions") }
        let (model, _) = try makeFixture()
        let initial = try seedAccount(in: model.store, id: "readonly-acct", displayName: "原名不变")
        let rt = model.added(initial)
        let accountDir = model.store.paths.accountDir(initial.id)

        XCTAssertEqual(chmod(accountDir.path, 0o500), 0)
        defer { _ = chmod(accountDir.path, 0o700) }

        XCTAssertThrowsError(try model.renameAccount(rt, to: "写入失败的新名"))
        XCTAssertEqual(rt.config.displayName, "原名不变")

        XCTAssertEqual(chmod(accountDir.path, 0o700), 0)
        let onDisk = try model.store.load(initial.id)
        XCTAssertEqual(onDisk.displayName, "原名不变")
        XCTAssertEqual(onDisk.generation, initial.generation)
        let files = try FileManager.default.contentsOfDirectory(atPath: accountDir.path)
        XCTAssertFalse(files.contains { $0.hasSuffix(".tmp") }, "No half-written temp file should remain: \(files)")
    }

    func testRenameWorksForPendingBindingAndOtherNetworkModes() throws {
        let (model, _) = try makeFixture()
        let pending = try seedAccount(in: model.store, id: "pending-acct", displayName: "账号 1",
                                      network: .fixedNode, pendingBinding: true)
        let restoreMarker = model.store.restorePendingFile(pending.id)
        try Data("pending\n".utf8).write(to: restoreMarker)
        let hostDirect = try seedAccount(in: model.store, id: "local-acct", displayName: "本机号",
                                         network: .hostDirect)

        let pendingRT = model.added(pending)
        let hostRT = model.added(hostDirect)

        XCTAssertTrue(NodeWizard.needsBinding(pendingRT))
        let pendingRenameItem = try XCTUnwrap(model.moreMenuSpec(for: pendingRT).items.first { $0.action == .rename })
        XCTAssertTrue(pendingRenameItem.isEnabled)

        let renamedPending = try model.renameAccount(pendingRT, to: "待绑定新名")
        XCTAssertEqual(renamedPending.displayName, "待绑定新名")
        XCTAssertEqual(renamedPending.id, pending.id)
        XCTAssertEqual(renamedPending.network, .fixedNode)
        XCTAssertTrue(renamedPending.proxy?.isPendingBinding == true)
        XCTAssertEqual(renamedPending.proxy?.keychainRef, AccountConfig.keychainRef(for: pending.id))
        XCTAssertTrue(NodeWizard.needsBinding(pendingRT))
        XCTAssertTrue(model.store.isFixedNodeLocked(pending.id))
        XCTAssertTrue(model.store.isRestorePending(pending.id))

        let renamedHost = try model.renameAccount(hostRT, to: "本机新名")
        XCTAssertEqual(renamedHost.displayName, "本机新名")
        XCTAssertEqual(renamedHost.network, .hostDirect)
        XCTAssertNil(renamedHost.proxy)
    }

    func testRenameWorksWhileAccountIsRunningWithoutDisturbingVMState() throws {
        let (model, _) = try makeFixture()
        let initial = try seedAccount(in: model.store, id: "running-acct", displayName: "账号 1", network: .offline)
        let rt = model.added(initial)
        defer { rt.teardown(error: nil) }

        let attempt = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        XCTAssertEqual(rt.vmState, .running)

        let renameItem = try XCTUnwrap(model.moreMenuSpec(for: rt).item(for: .rename))
        XCTAssertTrue(renameItem.isEnabled)

        let renamed = try model.renameAccount(rt, to: "运行中工作号")
        XCTAssertEqual(renamed.displayName, "运行中工作号")
        XCTAssertEqual(rt.vmState, .running)
        XCTAssertEqual(rt.id, initial.id)
        XCTAssertEqual(try model.store.load(initial.id).displayName, "运行中工作号")
    }

    func testRenameMenuGatesAndMainMenuValidation() throws {
        let (model, _) = try makeFixture()
        let config = try seedAccount(in: model.store, id: "menu-acct", displayName: "菜单测试")
        let rt = model.added(config)
        let delegate = AppDelegate(model: model, exportDiagnosticsAction: { _ in })

        XCTAssertTrue(MoreMenuSpec.mainMenuActions.contains(.rename))

        let menuItem = NSMenuItem(title: "", action: NSSelectorFromString("performAccountAction:"), keyEquivalent: "")
        menuItem.representedObject = MoreMenuSpec.Action.rename.rawValue
        XCTAssertTrue(delegate.validateMenuItem(menuItem))
        XCTAssertEqual(menuItem.title, "重命名…")
        XCTAssertNil(menuItem.toolTip)

        // Busy lifecycle operation disables rename.
        let opPermit = try XCTUnwrap(rt.beginOperation(.restart))
        XCTAssertFalse(delegate.validateMenuItem(menuItem))
        XCTAssertEqual(menuItem.toolTip, AccountTxn.Kind.restart.status)
        model.performMoreMenuAction(.rename, for: rt)
        XCTAssertNil(model.sheet)
        rt.finishOperation(opPermit)

        // Plugin edit disables rename.
        let pluginPermit = try XCTUnwrap(rt.beginPluginEdit("hello-http"))
        XCTAssertFalse(delegate.validateMenuItem(menuItem))
        XCTAssertEqual(menuItem.toolTip, AccountTxn.Kind.configurePlugin.status)
        model.performMoreMenuAction(.rename, for: rt)
        XCTAssertNil(model.sheet)
        rt.finishPluginEdit(pluginPermit)

        // Open sheet prevents replacing with rename sheet.
        model.sheet = .preferences
        XCTAssertFalse(delegate.validateMenuItem(menuItem))
        model.performMoreMenuAction(.rename, for: rt)
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.preferences.id)

        // Idle with no sheet opens rename sheet.
        model.sheet = nil
        model.performMoreMenuAction(.rename, for: rt)
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.renameAccount(rt).id)
    }

    func testControlServerCommandsRemainValidAfterRename() async throws {
        let (model, _) = try makeFixture()
        let initial = try seedAccount(in: model.store, id: "claude-work", displayName: "账号 1")
        let rt = model.added(initial)
        try model.setDefaultAccount(rt)
        let socketPath = model.store.paths.controlSocket.path

        _ = try model.renameAccount(rt, to: "客户项目")

        // `cch list` reflects updated display_name while keeping the original ID.
        let listResponse = try await sendControlRequest(.list, to: socketPath)
        XCTAssertTrue(listResponse.ok)
        XCTAssertEqual(listResponse.accounts.count, 1)
        XCTAssertEqual(listResponse.accounts[0].id, "claude-work")
        XCTAssertEqual(listResponse.accounts[0].displayName, "客户项目")

        // `cch use` (get_default) keeps default account pointing at the original ID with updated display_name.
        let defaultResponse = try await sendControlRequest(.getDefault, to: socketPath)
        XCTAssertTrue(defaultResponse.ok)
        XCTAssertEqual(defaultResponse.account, "claude-work")
        XCTAssertEqual(defaultResponse.displayName, "客户项目")

        // `cch use claude-work` (set_default) continues to locate the account by its unchanged ID.
        let setDefaultResponse = try await sendControlRequest(.setDefault(initial.id), to: socketPath)
        XCTAssertTrue(setDefaultResponse.ok)
        XCTAssertEqual(setDefaultResponse.account, "claude-work")
        XCTAssertEqual(setDefaultResponse.displayName, "客户项目")
    }
}

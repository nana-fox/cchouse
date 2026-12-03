import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

/// v0.1.2 host-side rules: no account before the runtime environment exists, the account name, the
/// background CLI launch, the 「默认账号」 controls and the download error wording.
@MainActor
final class V012HostTests: XCTestCase {
    private func source(_ rel: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/" + rel).standardizedFileURL, encoding: .utf8)
    }

    // MARK: baseNeedsSetup → no 新建

    func testNoNewAccountWhileRuntimeNeedsSetup() {
        XCTAssertFalse(AppModel.canCreateAccount(baseNeedsSetup: true))
        XCTAssertTrue(AppModel.canCreateAccount(baseNeedsSetup: false))
    }

    /// Every entry point to 新建 goes through the same gate: sidebar button, ⌘N menu, wizard apply.
    func testAllNewAccountEntryPointsAreGated() throws {
        let root = try source("UI/RootView.swift")
        XCTAssertTrue(root.contains(".disabled(!model.canCreateAccount)"), "sidebar 新建 must be disabled")
        XCTAssertTrue(root.contains("准备中…"))
        let delegate = try source("AppDelegate.swift")
        XCTAssertTrue(delegate.contains("item.action == #selector(newAccount) { return model?.canCreateAccount ?? false }"))
        let model = try source("AppModel.swift")
        let newAccount = try XCTUnwrap(model.range(of: "func newAccount(").map { String(model[$0.lowerBound...].prefix(600)) })
        XCTAssertTrue(newAccount.contains("canCreateAccount"), newAccount)
        let wizard = try source("UI/NodeSheet.swift")
        XCTAssertTrue(wizard.contains("canCreateAccount"))
    }

    // MARK: account name

    func testEmptyNameBecomesAccountN() {
        XCTAssertEqual(NodeWizard.displayName(typed: "  ", existing: []), "账号 1")
        XCTAssertEqual(NodeWizard.displayName(typed: "", existing: ["work", "账号 2"]), "账号 3")
        XCTAssertEqual(NodeWizard.displayName(typed: " 工作号 ", existing: []), "工作号")
    }

    func testNameErrorsShowBeforeCreate() {
        XCTAssertNil(NodeWizard.nameError(typed: "", existing: ["工作号"]))
        XCTAssertNil(NodeWizard.nameError(typed: "个人号", existing: ["工作号"]))
        XCTAssertEqual(NodeWizard.nameError(typed: " 工作号", existing: ["工作号"]), "已有同名账号「工作号」，换一个名称吧")
        XCTAssertNotNil(NodeWizard.nameError(typed: "WORK", existing: ["work"]))
        XCTAssertNotNil(NodeWizard.nameError(typed: String(repeating: "长", count: 41), existing: []))
        XCTAssertNil(NodeWizard.nameError(typed: String(repeating: "长", count: 40), existing: []))
    }

    func testDialResolutionOnlyAppliesToCurrentFirstHop() throws {
        let old = try NodeURI.parse("socks5://old.example.com:1080").get()
        let new = try NodeURI.parse("socks5://new.example.com:1080").get()
        let literal = try NodeURI.parse("socks5://192.0.2.19:1080").get()
        let pinned = try NodeURI.parse("socks5://new.example.com:1080?dial_ip=192.0.2.20").get()
        let dial = NodeWizard.Dial.resolved(host: old.host, ip: "192.0.2.18", source: "fixture")
        XCTAssertTrue(dial.isReady(for: old))
        XCTAssertFalse(dial.isReady(for: new))
        XCTAssertFalse(dial.isReady(for: nil))
        XCTAssertFalse(NodeWizard.Dial.notNeeded.isReady(for: new))
        XCTAssertTrue(dial.isReady(for: literal))
        XCTAssertTrue(dial.isReady(for: pinned))
        XCTAssertNil(dial.resolvedIP(for: NodeWizard.Dial.unpinnedDomain(new)))
        XCTAssertNil(dial.resolvedIP(for: NodeWizard.Dial.unpinnedDomain(pinned)))
    }

    func testStartCompletingAfterStopOrUpgradeCannotPublishRunning() {
        var state = AccountRuntime.VMState.starting
        XCTAssertEqual(AccountRuntime.startDisposition(isCurrent: true, state: state, succeeded: true), .run)
        XCTAssertEqual(AccountRuntime.beginStopping(&state), .waitForStart)
        XCTAssertEqual(state, .stopping)
        XCTAssertNil(AccountRuntime.beginStopping(&state))
        // The same old NAT machine is still owned while the upgrade waits for stop completion.
        XCTAssertEqual(AccountRuntime.startDisposition(isCurrent: true, state: state, succeeded: true), .finishStop)
        XCTAssertEqual(AccountRuntime.startDisposition(isCurrent: true, state: state, succeeded: false), .finishStop)
        // A replacement may be starting by the time an old machine returns. Stop only that old instance.
        XCTAssertEqual(AccountRuntime.startDisposition(isCurrent: false, state: .starting, succeeded: true), .stopDetached)
        XCTAssertEqual(AccountRuntime.startDisposition(isCurrent: false, state: .starting, succeeded: false), .discard)
    }

    // MARK: cch launches the app in the background

    func testCLILaunchKeepsWindowHidden() {
        XCTAssertTrue(AppDelegate.showsWindowAtLaunch(environment: [:]))
        XCTAssertTrue(AppDelegate.showsWindowAtLaunch(environment: ["CCH_LAUNCHED_BY_CLI": "0"]))
        XCTAssertFalse(AppDelegate.showsWindowAtLaunch(environment: ["CCH_LAUNCHED_BY_CLI": "1"]))
        XCTAssertEqual("\(AppDelegate.launchedByCLIKey)=1", "CCH_LAUNCHED_BY_CLI=1") // matches AppLauncher.backgroundFlag
    }

    /// The old pop-up approval window is gone: the question lives in the user's terminal.
    func testNoFolderApprovalWindowLeft() throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/FolderAccessPrompter.swift").standardizedFileURL.path))
        let server = try source("ControlServer.swift")
        XCTAssertFalse(server.contains("askFolderAccess"))
        XCTAssertTrue(server.contains("folder_unshared"))
        XCTAssertTrue(server.contains("folder_changed"))
    }

    // MARK: 默认账号 only when it means something

    func testDefaultControlsNeedTwoAccountsAndCLI() {
        XCTAssertFalse(AppModel.showsDefaultControls(accounts: 1, cliInstalled: true))
        XCTAssertFalse(AppModel.showsDefaultControls(accounts: 3, cliInstalled: false))
        XCTAssertTrue(AppModel.showsDefaultControls(accounts: 2, cliInstalled: true))
    }

    // MARK: download errors in plain words

    private func message(_ s: BaseSetup.State) -> (String, String?) {
        guard case .failed(let m, let d) = s else { XCTFail("\(s)"); return ("", nil) }
        return (m, d)
    }

    func testDownloadFailuresAreExplained() {
        let offline = message(BaseSetup.failure(BaseDownload.Failure.download(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)), resumable: true))
        XCTAssertTrue(offline.0.contains("没有联网") && offline.0.contains("继续下载"), offline.0)
        XCTAssertNotNil(offline.1, "technical reason kept under 详细原因")
        let blocked = message(BaseSetup.failure(BaseDownload.Failure.download(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)), resumable: false))
        XCTAssertTrue(blocked.0.contains("高级选项"), blocked.0)
        XCTAssertTrue(message(BaseSetup.failure(BaseDownload.Failure.http(404), resumable: true)).0.contains("下载地址已失效"))
        XCTAssertTrue(message(BaseSetup.failure(BaseDownload.Failure.http(503), resumable: false)).0.contains("请重试"))
    }

    func testChecksumAndFormatFailuresChangeNothing() {
        struct E: Error, CustomStringConvertible { let description: String }
        XCTAssertTrue(message(BaseSetup.failure(E(description: "运行环境 SHA-256 不匹配：a ≠ b"), resumable: true)).0.contains("没有做任何改动"))
        XCTAssertTrue(message(BaseSetup.failure(E(description: "这不是运行环境：缺少 manifest"), resumable: false)).0.contains("不是可用的 cchouse 运行环境"))
        XCTAssertTrue(message(BaseSetup.failure(E(description: "磁盘空间不足"), resumable: false)).0.contains("3 GB"))
    }

    // MARK: vocabulary

    /// The reset warning names exactly which files will be erased. General UI uses everyday terminology.
    func testUserFacingVocabulary() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/CCHouseKit/UI").standardizedFileURL
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix(".swift") {
            let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for quoted in line.split(separator: "\"").enumerated().filter({ $0.offset % 2 == 1 }).map(\.element) {
                    for bad in ["底包", "客机", "虚拟机", "宿主机"] {
                        if name == "NodeSheet.swift", bad == "客机", quoted == "将清空客机内所有文件，节点与共享文件夹保留。" {
                            continue
                        }
                        XCTAssertFalse(quoted.contains(bad), "\(name): \"\(quoted)\"")
                    }
                }
            }
        }
    }
}

@MainActor
final class ClipboardOptOutMigrationTests: XCTestCase {
    private func makeStore() throws -> AccountStore {
        let paths = CCHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cch-clip-\(UUID().uuidString)"))
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        try store.writeState(GlobalState(clipboardSync: false))
        return store
    }

    private func add(_ id: AccountID, to store: AccountStore, createdAt: Date = Date()) throws -> AccountConfig {
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        let config = AccountConfig(id: id, displayName: "Fixture", macAddress: "02:11:22:33:44:55",
                                   cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                   createdAt: createdAt, machineIdB64: "AAAA")
        try store.save(config)
        return config
    }

    func testUnreadableAccountAndDirectoryKeepTheOptOut() throws {
        let store = try makeStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let good = try add(AccountID("cc01")!, to: store)
        let bad = AccountID("cc02")!
        try FileManager.default.createDirectory(at: store.paths.accountDir(bad), withIntermediateDirectories: true)
        var loaded = store.loadAllReporting()
        XCTAssertEqual(loaded.failures.map { $0.0 }, [bad])
        XCTAssertFalse(try store.migrateClipboardOptOut(store.loadState(), accounts: &loaded).clipboardSync)
        XCTAssertFalse(store.loadState().clipboardSync)
        let runtime = AccountRuntime(config: good, store: store, legacyClipboardDisabled: true)
        XCTAssertFalse(runtime.clipboardSyncEnabled)
        runtime.setClipboardSync(true)
        XCTAssertFalse(runtime.clipboardSyncEnabled)

        try FileManager.default.moveItem(at: store.paths.accountsDir, to: store.paths.root.appendingPathComponent("accounts-away"))
        loaded = store.loadAllReporting()
        XCTAssertNotNil(loaded.enumerationError)
        XCTAssertFalse(try store.migrateClipboardOptOut(store.loadState(), accounts: &loaded).clipboardSync)
        XCTAssertFalse(store.loadState().clipboardSync)
    }

    func testPartialSaveKeepsMarkerUntilRetryPersistsAllAccounts() throws {
        let store = try makeStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let first = try add(AccountID("cc01")!, to: store, createdAt: Date(timeIntervalSince1970: 1))
        let last = try add(AccountID("cc02")!, to: store)
        var loaded = store.loadAllReporting()
        let lastConfig = store.paths.configFile(last.id)
        try FileManager.default.removeItem(at: lastConfig)
        try FileManager.default.createDirectory(at: lastConfig, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.migrateClipboardOptOut(store.loadState(), accounts: &loaded))
        XCTAssertFalse(store.loadState().clipboardSync)
        XCTAssertFalse(try store.load(first.id).clipboardSync)

        try FileManager.default.removeItem(at: lastConfig)
        try store.save(last)
        loaded = store.loadAllReporting()
        XCTAssertTrue(try store.migrateClipboardOptOut(store.loadState(), accounts: &loaded).clipboardSync)
        XCTAssertTrue(store.loadState().clipboardSync)
        XCTAssertEqual(store.loadAll().map(\.clipboardSync), [false, false])
    }

    func testFailedClipboardSaveRemainsOffForTheLiveAccount() throws {
        let store = try makeStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let config = try add(AccountID("cc01")!, to: store)
        let runtime = AccountRuntime(config: config, store: store)
        let configFile = store.paths.configFile(config.id)
        try FileManager.default.removeItem(at: configFile)
        try FileManager.default.createDirectory(at: configFile, withIntermediateDirectories: false)
        runtime.setClipboardSync(false)
        XCTAssertFalse(runtime.clipboardSyncEnabled)
        runtime.setClipboardSync(true)
        XCTAssertFalse(runtime.clipboardSyncEnabled)
    }
}

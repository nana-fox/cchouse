import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

/// v0.1.2 host-side rules: no account before the runtime environment exists, the account name, the
/// background CLI launch, the 「默认账号」 controls and the download error wording.
@MainActor
final class V012HostTests: XCTestCase {
    // MARK: baseNeedsSetup → no 新建

    func testNoNewAccountWhileRuntimeNeedsSetup() {
        XCTAssertFalse(AppModel.canCreateAccount(baseNeedsSetup: true))
        XCTAssertTrue(AppModel.canCreateAccount(baseNeedsSetup: false))
    }

    // MARK: account name

    func testEmptyNameBecomesAccountN() {
        XCTAssertEqual(NodeWizard.displayName(typed: "  ", existing: []), "环境 1")
        XCTAssertEqual(NodeWizard.displayName(typed: "", existing: ["work", "环境 2"]), "环境 3")
        // Legacy "账号 1" coexists with new "环境 N" numbering without colliding or migrating.
        XCTAssertEqual(NodeWizard.displayName(typed: "", existing: ["账号 1"]), "环境 2")
        XCTAssertEqual(NodeWizard.displayName(typed: "", existing: ["账号 1", "环境 2"]), "环境 3")
        XCTAssertEqual(NodeWizard.displayName(typed: " 工作号 ", existing: []), "工作号")
        // AccountID keeps pinyin conversion and account-N fallback for both legacy and new names.
        let legacyID = AccountID.make(forDisplayName: "账号 1", taken: [])
        let newID = AccountID.make(forDisplayName: "环境 1", taken: [legacyID.rawValue])
        XCTAssertNotEqual(legacyID, newID)
        XCTAssertEqual(AccountID.make(forDisplayName: "!!!", taken: []), AccountID("account-1"))
    }

    func testNameErrorsShowBeforeCreate() {
        XCTAssertNil(NodeWizard.nameError(typed: "", existing: ["工作号"]))
        XCTAssertNil(NodeWizard.nameError(typed: "个人号", existing: ["工作号"]))
        XCTAssertEqual(NodeWizard.nameError(typed: " 工作号", existing: ["工作号"]), "已有同名环境「工作号」，换一个名称吧")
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
    func testDefaultControlsNeedTwoAccountsAndCLI() {
        XCTAssertFalse(AppModel.showsDefaultControls(accounts: 1, cliInstalled: true))
        XCTAssertFalse(AppModel.showsDefaultControls(accounts: 3, cliInstalled: false))
        XCTAssertTrue(AppModel.showsDefaultControls(accounts: 2, cliInstalled: true))
    }

    // MARK: download errors in plain words

    func testSourceLintUserFacingVocabulary() throws {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/CCHouseKit/UI").standardizedFileURL
        let dirs = [base, base.appendingPathComponent("Specs")]
        let banned = ["底包", "客机", "虚拟机", "宿主机", "固定节点", "两跳", "前置节点", "出口节点", "丢弃断点", "启动未确认"]
        for dir in dirs {
            for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix(".swift") {
                let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
                for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    for quoted in line.split(separator: "\"").enumerated().filter({ $0.offset % 2 == 1 }).map(\.element) {
                        for bad in banned {
                            XCTAssertFalse(quoted.contains(bad), "\(name): \"\(quoted)\"")
                        }
                    }
                }
            }
        }
    }
}

@MainActor
final class ClipboardAlwaysOnCompatibilityTests: XCTestCase {
    func testLegacyFalseClipboardStateAndConfigNormalizeToAlwaysOn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-clip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        try Data(#"{"clipboard_sync":false,"selected_account":"cc01"}"#.utf8).write(to: paths.stateFile)
        let good = try XCTUnwrap(AccountID("cc01"))
        try FileManager.default.createDirectory(at: paths.accountDir(good), withIntermediateDirectories: true)
        let rawConfig = """
        {"id":"cc01","display_name":"Fixture","mac_address":"02:11:22:33:44:55","cpus":2,"memory_mib":2048,
         "network":{"mode":"offline"},"shared_folders":[],"clipboard_sync":false,
         "created_at":"2026-12-01T18:00:00Z","machine_id_b64":"AAAA"}
        """
        try Data(rawConfig.utf8).write(to: paths.configFile(good))

        // Even with a broken sibling directory present, legacy clipboard_sync=false never blocks startup.
        let bad = try XCTUnwrap(AccountID("cc02"))
        try FileManager.default.createDirectory(at: paths.accountDir(bad), withIntermediateDirectories: true)

        XCTAssertTrue(store.loadState().clipboardSync)
        let loaded = try store.load(good)
        XCTAssertTrue(loaded.clipboardSync)
        let runtime = AccountRuntime(config: loaded, store: store)
        XCTAssertTrue(runtime.clipboardSyncEnabled)
    }
}

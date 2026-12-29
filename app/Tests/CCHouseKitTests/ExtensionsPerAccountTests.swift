import AppKit
import CCHCore
import CryptoKit
import Darwin
import Foundation
import os
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class ExtensionsPerAccountTests: XCTestCase {
    nonisolated private static let now = Date()
    private static var issuedAtString: String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: now.addingTimeInterval(-3600))
    }
    private static var expiresAtString: String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: now.addingTimeInterval(30 * 86_400))
    }
    private static let diskA = String(repeating: "a", count: 64)
    private static let desktopArtifact = Data("extensions per-account deb\n".utf8)
    private static let desktopPkgDigest = DesktopAppRules.digest(desktopArtifact)
    private static let desktopPkgURL = "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/example.deb"
    private static let pluginID = "hello-http"
    private static let otherPluginID = "other-http"
    private static let elf: Data = {
        var data = Data(repeating: 0, count: 64)
        data.replaceSubrange(0..<7, with: [0x7f, 69, 76, 70, 2, 1, 1])
        data[16] = 2
        data[18] = 183
        data[20] = 1
        data[52] = 64
        return data
    }()
    private let signer = Curve25519.Signing.PrivateKey()
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            while let child = entries?.nextObject() as? URL {
                if (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    _ = chmod(child.path, 0o700)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
        Origin.set(nil)
    }

    // MARK: - PluginManager: disable no-op & per-account remove

    func testDisableWithoutKeyIsNoOpAndPreservesFileBytes() async throws {
        let (model, paths, _) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let acct1 = try XCTUnwrap(AccountID("acct1"))
        let (archive1, _) = try makePluginArchive(id: Self.pluginID, in: paths)
        let (archive2, _) = try makePluginArchive(id: Self.otherPluginID, in: paths)
        _ = try await model.plugins.addLocal(archive1.path)
        _ = try await model.plugins.addLocal(archive2.path)

        let settingsFile = paths.accountPluginsFile(acct1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: settingsFile.path))

        // 1. Missing plugins.json: disable must not create the file.
        _ = try await model.plugins.disable(Self.pluginID, selection: .init(accountFlag: acct1.rawValue))
        XCTAssertFalse(FileManager.default.fileExists(atPath: settingsFile.path),
                       "disable without key must not create plugins.json")

        // 2. Existing plugins.json with another key: disable of missing key must leave exact bytes untouched.
        _ = try await model.plugins.enable(Self.otherPluginID, selection: .init(accountFlag: acct1.rawValue))
        let bytesBefore = try Data(contentsOf: settingsFile)
        _ = try await model.plugins.disable(Self.pluginID, selection: .init(accountFlag: acct1.rawValue))
        let bytesAfter = try Data(contentsOf: settingsFile)
        XCTAssertEqual(bytesAfter, bytesBefore, "disable without key must preserve exact plugins.json bytes")
        if case .available(let settings) = AccountPluginSettings.read(acct1, in: paths) {
            XCTAssertNil(settings.plugins[Self.pluginID])
            XCTAssertEqual(settings.plugins[Self.otherPluginID]?.enabled, true)
        } else {
            XCTFail("Expected readable settings")
        }
    }

    func testRemoveFromAccountDeletesOnlyTargetKeyAndPreservesSecretsOtherAccountAndGlobalLibrary() async throws {
        let home = makeTempDir(prefix: "cch-home")
        let (model, paths, _) = try makeModel(accounts: [
            ("acct1", .fixedNode, Self.diskA),
            ("acct2", .fixedNode, Self.diskA),
        ], home: home)
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let acct1 = try XCTUnwrap(AccountID("acct1"))
        let acct2 = try XCTUnwrap(AccountID("acct2"))
        let (archive, _) = try makePluginArchive(id: Self.pluginID, in: paths, hostEligible: true)
        let entry = try await model.plugins.addLocal(archive.path)

        _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: acct1.rawValue))
        _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: acct2.rawValue))
        let cred1Before = try XCTUnwrap(try PluginSecrets(paths: paths).load(acct1, plugin: entry.id))
        let cred2Before = try XCTUnwrap(try PluginSecrets(paths: paths).load(acct2, plugin: entry.id))

        // Activate host Claude Code for acct1 so per-account remove must auto-restore it.
        _ = try await PluginTestService.seedActivation(model.plugins, model: model, id: entry.id, selection: .init(accountFlag: acct1.rawValue))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.pluginHostActivationFile.path))

        let removed = try await model.plugins.remove(entry.id, from: .init(accountFlag: acct1.rawValue))
        XCTAssertEqual(removed.account, acct1)
        XCTAssertEqual(PluginRowSpec.disconnectionFeedback(removed.hostRestore), "已断开接入，原设置已恢复")
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pluginHostActivationFile.path))

        // acct1 key is deleted, token & port preserved.
        if case .available(let s1) = AccountPluginSettings.read(acct1, in: paths) {
            XCTAssertNil(s1.plugins[entry.id])
        } else {
            XCTFail("Expected readable settings for acct1")
        }
        XCTAssertEqual(try PluginSecrets(paths: paths).load(acct1, plugin: entry.id), cred1Before)

        // acct2 is untouched.
        if case .available(let s2) = AccountPluginSettings.read(acct2, in: paths) {
            XCTAssertEqual(s2.plugins[entry.id]?.enabled, true)
        } else {
            XCTFail("Expected readable settings for acct2")
        }
        XCTAssertEqual(try PluginSecrets(paths: paths).load(acct2, plugin: entry.id), cred2Before)

        // Global library still has entry in .installed state (not .removing) and artifact on disk.
        let libEntry = try XCTUnwrap(model.store.pluginLibrary?.plugins.first(where: { $0.id == entry.id }))
        XCTAssertEqual(libEntry.state, .installed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(paths.pluginArtifact(entry.sha256)).path))
    }

    func testRemoveFromAccountWithoutKeyIsNoOpAndPreservesFileBytes() async throws {
        let (model, paths, _) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let acct1 = try XCTUnwrap(AccountID("acct1"))
        let (archive1, _) = try makePluginArchive(id: Self.pluginID, in: paths)
        let (archive2, _) = try makePluginArchive(id: Self.otherPluginID, in: paths)
        _ = try await model.plugins.addLocal(archive1.path)
        _ = try await model.plugins.addLocal(archive2.path)

        let settingsFile = paths.accountPluginsFile(acct1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: settingsFile.path))

        // 1. Missing plugins.json: remove(_:from:) must not create the file.
        _ = try await model.plugins.remove(Self.pluginID, from: .init(accountFlag: acct1.rawValue))
        XCTAssertFalse(FileManager.default.fileExists(atPath: settingsFile.path),
                       "remove(_:from:) without key must not create plugins.json")

        // 2. Existing plugins.json with another key: remove(_:from:) of missing key must leave exact bytes untouched.
        _ = try await model.plugins.enable(Self.otherPluginID, selection: .init(accountFlag: acct1.rawValue))
        let bytesBefore = try Data(contentsOf: settingsFile)
        _ = try await model.plugins.remove(Self.pluginID, from: .init(accountFlag: acct1.rawValue))
        let bytesAfter = try Data(contentsOf: settingsFile)
        XCTAssertEqual(bytesAfter, bytesBefore, "remove(_:from:) without key must preserve exact plugins.json bytes")
        if case .available(let settings) = AccountPluginSettings.read(acct1, in: paths) {
            XCTAssertNil(settings.plugins[Self.pluginID])
            XCTAssertEqual(settings.plugins[Self.otherPluginID]?.enabled, true)
        } else {
            XCTFail("Expected readable settings")
        }
    }

    func testRemoveFromAccountDeletesKeyEvenWhenHostRestoreFails() async throws {
        let home = makeTempDir(prefix: "cch-home-restore-fail")
        let (model, paths, _) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA)], home: home)
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let acct1 = try XCTUnwrap(AccountID("acct1"))
        let (archive, _) = try makePluginArchive(id: Self.pluginID, in: paths, hostEligible: true)
        let entry = try await model.plugins.addLocal(archive.path)

        _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: acct1.rawValue))
        _ = try await PluginTestService.seedActivation(model.plugins, model: model, id: entry.id, selection: .init(accountFlag: acct1.rawValue))

        // Tamper host Claude Code settings.json so automatic restore refuses to overwrite it.
        let settingsURL = home.appendingPathComponent(".claude/settings.json")
        let corruptHostBytes = Data("{".utf8)
        try FileOps.writeAtomically(corruptHostBytes, to: settingsURL, mode: 0o600)

        do {
            _ = try await model.plugins.remove(entry.id, from: .init(accountFlag: acct1.rawValue))
            XCTFail("Expected remove(_:from:) to surface host restore failure")
        } catch {
            XCTAssertEqual(PluginManager.errorCode(error), .writeFailed)
            XCTAssertTrue(PluginManager.errorMessage(error).contains("扩展已停止，原设置未恢复"),
                          "Unexpected error message: \(PluginManager.errorMessage(error))")
        }

        // The account key must already be deleted from plugins.json despite the host restore failure.
        if case .available(let s1) = AccountPluginSettings.read(acct1, in: paths) {
            XCTAssertNil(s1.plugins[entry.id], "remove(_:from:) must delete the account key even when host restore fails")
        } else {
            XCTFail("Expected readable settings for acct1")
        }
        XCTAssertEqual(try Data(contentsOf: settingsURL), corruptHostBytes)
    }

    func testEnableDisallowedAccountThrowsAndWritesNoFile() async throws {
        let (model, paths, _) = try makeModel(accounts: [
            ("offline1", .offline, Self.diskA),
            ("direct1", .hostDirect, Self.diskA),
        ])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let (archive, _) = try makePluginArchive(id: Self.pluginID, in: paths)
        let entry = try await model.plugins.addLocal(archive.path)

        for rawID in ["offline1", "direct1"] {
            let id = try XCTUnwrap(AccountID(rawID))
            do {
                _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: rawID))
                XCTFail("Expected notAllowed for \(rawID)")
            } catch {
                XCTAssertEqual(error as? PluginControlError, .notAllowed, rawID)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.accountPluginsFile(id).path),
                           "Disallowed account must not write plugins.json")
        }
    }

    // MARK: - Overview card filtering & desktopRowVisible

    func testArrowNavigationUsesVisibleDestinationsAndRecoversFromHiddenService() {
        let visible: [SidebarDestination] = [.tab(.overview), .tab(.browser), .tab(.terminal)]
        let hidden = SidebarDestination.service("hidden")
        XCTAssertEqual(SidebarDestination.adjacent(to: visible[0], in: visible, forward: true), visible[1])
        XCTAssertEqual(SidebarDestination.adjacent(to: visible[1], in: visible, forward: false), visible[0])
        XCTAssertNil(SidebarDestination.adjacent(to: visible[2], in: visible, forward: true))
        XCTAssertNil(SidebarDestination.adjacent(to: visible[0], in: visible, forward: false))
        XCTAssertEqual(SidebarDestination.adjacent(to: hidden, in: visible, forward: true), visible.first)
        XCTAssertEqual(SidebarDestination.adjacent(to: hidden, in: visible, forward: false), visible.last)
        XCTAssertNil(SidebarDestination.adjacent(to: hidden, in: [], forward: false))
    }

    /// Issue #587: real key events through the hosted sidebar. Arrows only move the focus; Return and Space enter.
    func testSidebarArrowsMoveFocusAndOnlyReturnOrSpaceEnters() async throws {
        let (model, paths, _) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA)])
        defer {
            model.plugins.cancelRecovery()
            model.shutdownControl()
        }
        model.store.availableBytes = { _ in 1 << 40 }
        let rt = model.runtimes[0]
        var starts = 0
        rt.onStartVMForTesting = { _, _, _ in starts += 1; return true }
        model.selectedID = rt.id
        let target = PluginAccountSelection(accountFlag: rt.id.rawValue)
        for id in [Self.pluginID, Self.otherPluginID] {
            let entry = try await model.plugins.addLocal(try makePluginArchive(id: id, in: paths).0.path)
            _ = try await model.plugins.enable(entry.id, selection: target)
            _ = try await model.plugins.disable(entry.id, selection: target)
        }
        let services = try XCTUnwrap(model.sidebarServices(for: rt)).map(\.id)
        XCTAssertEqual(services.count, 2)

        let window = SidebarKeyWindow(model: model)
        defer { window.close() }
        window.clickOverview()

        for _ in 0..<6 {
            await window.press(.down)
            XCTAssertEqual(model.tab, .overview)
            XCTAssertNil(model.serviceID)
            XCTAssertEqual(starts, 0, "Moving the focus must not start the environment")
        }
        await window.press(.enter)
        XCTAssertEqual(model.serviceID, services.last)

        await window.press(.up)
        XCTAssertEqual(model.serviceID, services.last)
        await window.press(.space)
        XCTAssertEqual(model.serviceID, services.first)

        for _ in 0..<6 { await window.press(.up) }
        XCTAssertEqual(model.serviceID, services.first)
        await window.press(.enter)
        XCTAssertNil(model.serviceID)
        XCTAssertEqual(model.tab, .overview)

        await window.press(.down)
        XCTAssertEqual(starts, 0)
        await window.press(.enter, beforeSettling: { model.setTab(.overview) })
        XCTAssertEqual(model.tab, .overview)
        XCTAssertEqual(starts, 0, "A superseded key press must not start the environment")
        await window.press(.enter)
        XCTAssertEqual(model.tab, .browser)
        XCTAssertEqual(starts, 1, "Return enters like a click, including the start")
    }

    func testSidebarFocusLeavesHiddenAndRemovedExtensions() async throws {
        let (model, paths, _) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA)])
        defer {
            model.plugins.cancelRecovery()
            model.shutdownControl()
        }
        let rt = model.runtimes[0]
        rt.onStartVMForTesting = { _, _, _ in XCTFail("unexpected boot"); return true }
        model.selectedID = rt.id
        let target = PluginAccountSelection(accountFlag: rt.id.rawValue)
        for id in [Self.pluginID, Self.otherPluginID] {
            let entry = try await model.plugins.addLocal(try makePluginArchive(id: id, in: paths).0.path)
            _ = try await model.plugins.enable(entry.id, selection: target)
            _ = try await model.plugins.disable(entry.id, selection: target)
        }
        let services = try XCTUnwrap(model.sidebarServices(for: rt)).map(\.id)
        let window = SidebarKeyWindow(model: model)
        defer { window.close() }
        window.clickOverview()

        for _ in 0..<4 { await window.press(.down) }
        model.setSidebarVisibility(false, for: .service(services[1]), in: rt)
        window.settle()
        await window.press(.enter)
        XCTAssertNil(model.serviceID, "The hidden row must not be entered")
        XCTAssertEqual(model.tab, .overview)

        for _ in 0..<3 { await window.press(.down) }
        await window.press(.enter)
        XCTAssertEqual(model.serviceID, services[0], "The focus continues from the current page")
        _ = try await model.plugins.remove(services[0], from: target)
        window.settle()
        await window.press(.enter)
        XCTAssertNil(model.serviceID)
        XCTAssertEqual(model.tab, .overview)
    }

    /// Issue #594: same environment and extension IDs in two data roots.
    func testHiddenSidebarItemsStayInTheirDataRoot() throws {
        let accounts = [("acct1", NetworkMode.fixedNode, Self.diskA)]
        let (first, firstPaths, _) = try makeModel(accounts: accounts)
        let (second, secondPaths, _) = try makeModel(accounts: accounts)
        defer { for model in [first, second] { model.plugins.cancelRecovery(); model.shutdownControl() } }
        let item = SidebarDestination.tab(.application)
        for (here, there) in [(first, second), (second, first)] {
            here.setSidebarVisibility(false, for: item, in: here.runtimes[0])
            XCTAssertFalse(here.sidebarVisible(item, in: here.runtimes[0]))
            XCTAssertTrue(there.sidebarVisible(item, in: there.runtimes[0]))
            there.setSidebarVisibility(false, for: item, in: there.runtimes[0])
            here.setSidebarVisibility(true, for: item, in: here.runtimes[0])
            XCTAssertFalse(there.sidebarVisible(item, in: there.runtimes[0]), "Showing it here must not show it there")
            here.setSidebarVisibility(false, for: item, in: here.runtimes[0])
            here.forgetSidebarPreferences(for: here.runtimes[0])
            XCTAssertTrue(here.sidebarVisible(item, in: here.runtimes[0]))
            XCTAssertFalse(there.sidebarVisible(item, in: there.runtimes[0]), "Deleting an environment only clears its own root")
            there.setSidebarVisibility(true, for: item, in: there.runtimes[0])
        }
        first.setSidebarVisibility(false, for: item, in: first.runtimes[0])
        XCTAssertEqual(AccountStore(paths: firstPaths).loadState().hiddenSidebarItems, ["acct1.tab.application"])
        XCTAssertEqual(AccountStore(paths: secondPaths).loadState().hiddenSidebarItems ?? [], [])
    }

    func testOnlyTheDefaultDataRootImportsTheOldSidebarRecords() throws {
        XCTAssertNotNil(AppModel.legacySidebarDefaults(for: .resolve(environment: [:])))
        let explicit = ["CCHOUSE_HOME": CCHPaths.resolve(environment: [:]).root.path]
        XCTAssertNotNil(AppModel.legacySidebarDefaults(for: .resolve(environment: explicit)), "The same root, named explicitly")
        XCTAssertNil(AppModel.legacySidebarDefaults(for: .resolve(environment: ["CCHOUSE_HOME": "/tmp/cch-other"])))

        let defaults = MemoryDefaults()
        let oldKeys = ["sidebar.hidden.acct1.tab.application", "sidebar.hidden.acct2.service.keep"]
        func writeOldRecords() { oldKeys.forEach { defaults.set(true, forKey: $0) }; defaults.set("x", forKey: "other") }
        func remaining() -> [String] { oldKeys.filter { defaults.object(forKey: $0) != nil } }
        writeOldRecords()

        let (model, paths, store) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let item = SidebarDestination.tab(.application)
        XCTAssertTrue(model.sidebarVisible(item, in: model.runtimes[0]))
        XCTAssertEqual(remaining(), oldKeys, "Another data root neither reads nor changes the old records")

        // state.json cannot be replaced by a file: keep the old records for the next launch.
        try? FileManager.default.removeItem(at: paths.stateFile)
        try FileManager.default.createDirectory(at: paths.stateFile.appendingPathComponent("busy"), withIntermediateDirectories: true)
        model.importSidebarItems(from: defaults)
        XCTAssertFalse(model.sidebarVisible(item, in: model.runtimes[0]))
        XCTAssertEqual(remaining(), oldKeys)
        let service = SidebarDestination.service("new")
        model.setSidebarVisibility(false, for: service, in: model.runtimes[0])
        XCTAssertTrue(model.sidebarVisible(service, in: model.runtimes[0]), "An unsaved choice leaves the item visible")

        try FileManager.default.removeItem(at: paths.stateFile)
        model.importSidebarItems(from: defaults)
        XCTAssertEqual(store.loadState().hiddenSidebarItems, ["acct1.tab.application", "acct2.service.keep"])
        XCTAssertEqual(remaining(), [])
        XCTAssertEqual(defaults.string(forKey: "other"), "x")

        // Later choices win over records an older version may write again.
        model.setSidebarVisibility(true, for: item, in: model.runtimes[0])
        writeOldRecords()
        model.importSidebarItems(from: defaults)
        XCTAssertTrue(model.sidebarVisible(item, in: model.runtimes[0]))
        XCTAssertEqual(remaining(), [])
    }

    func testLaunchImportsTheOldSidebarRecordsBeforeCleaningUp() throws {
        let defaults = MemoryDefaults()
        defaults.set(true, forKey: "sidebar.hidden.acct1.tab.application")
        let root = makeTempDir(prefix: "cch-ext594")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        try store.save(AccountConfig(id: try XCTUnwrap(AccountID("acct1")), displayName: "acct1", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA"))
        let model = try AppModel(paths: paths, secrets: store.secrets, legacySidebarDefaults: defaults)
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        XCTAssertFalse(model.sidebarVisible(.tab(.application), in: model.runtimes[0]))
        XCTAssertEqual(store.loadState().hiddenSidebarItems, ["acct1.tab.application"])
        XCTAssertNil(defaults.object(forKey: "sidebar.hidden.acct1.tab.application"))
    }

    func testSidebarExtensionGroupTracksVisibleRowsInCurrentEnvironment() async throws {
        let (model, paths, _) = try makeModel(accounts: [
            ("acct1", .fixedNode, Self.diskA), ("acct2", .offline, Self.diskA)
        ])
        defer {
            model.plugins.cancelRecovery()
            model.shutdownControl()
        }
        let first = model.runtimes[0], second = model.runtimes[1]
        func rows(_ rt: AccountRuntime) -> SidebarExtensions {
            model.sidebarExtensions(for: rt, services: model.sidebarServices(for: rt))
        }
        XCTAssertFalse(rows(first).hasRows)
        let (archive, _) = try makePluginArchive(id: Self.pluginID, in: paths)
        let entry = try await model.plugins.addLocal(archive.path)
        XCTAssertFalse(rows(first).hasRows, "A cached download does not belong to this environment")
        let target = PluginAccountSelection(accountFlag: first.id.rawValue)
        _ = try await model.plugins.enable(entry.id, selection: target)
        _ = try await model.plugins.disable(entry.id, selection: target)
        XCTAssertTrue(rows(first).hasRows, "Stopping the service must not remove the shortcut")
        XCTAssertFalse(rows(second).hasRows)
        model.setSidebarVisibility(false, for: .service(entry.id), in: first)
        XCTAssertFalse(rows(first).hasRows)
        XCTAssertTrue(model.sidebarExtensions(for: first, services: nil).needsCheck)
        model.setSidebarVisibility(true, for: .service(entry.id), in: first)
        XCTAssertTrue(rows(first).hasRows)
        _ = try await model.plugins.remove(entry.id, from: target)
        XCTAssertFalse(rows(first).hasRows)
    }

    func testSidebarServiceRoutingAndIsolation() async throws {
        let (model, paths, _) = try makeModel(accounts: [
            ("acct1", .fixedNode, Self.diskA), ("acct2", .fixedNode, Self.diskA)
        ])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let first = model.runtimes[0], second = model.runtimes[1]
        model.selectedID = first.id
        let (archive, _) = try makePluginArchive(id: Self.pluginID, in: paths)
        let entry = try await model.plugins.addLocal(archive.path)
        XCTAssertEqual(model.sidebarServices(for: first)?.count, 0)
        let target = PluginAccountSelection(accountFlag: first.id.rawValue)
        _ = try await model.plugins.enable(entry.id, selection: target)
        _ = try await model.plugins.disable(entry.id, selection: target)
        XCTAssertEqual(model.sidebarServices(for: first)?.map(\.id), [entry.id])
        XCTAssertFalse(model.visibleTabs.contains(.application))
        let before = first.plugins.settings
        let service = SidebarDestination.service(entry.id)
        model.setSidebarVisibility(false, for: service, in: first)
        model.global = model.store.loadState()
        XCTAssertFalse(model.sidebarVisible(service, in: first))
        XCTAssertTrue(model.sidebarVisible(service, in: second))
        model.showService(entry.id, in: first)
        XCTAssertEqual(model.serviceID, entry.id)
        XCTAssertEqual(first.plugins.settings, before)
        model.setTab(.overview)
        XCTAssertNil(model.serviceID)
        model.sheet = .preferences
        model.showService(entry.id, in: first)
        XCTAssertNil(model.serviceID)
        model.sheet = nil
        model.showService(entry.id, in: first)
        model.selectedID = second.id
        XCTAssertNil(model.serviceID)
        model.showService(entry.id, in: first)
        XCTAssertNil(model.serviceID)
        model.selectedID = first.id
        model.showService(entry.id, in: first)
        _ = try await model.plugins.remove(entry.id, from: target)
        XCTAssertNil(model.serviceID)
        XCTAssertTrue(model.sidebarVisible(service, in: first))

        _ = try await model.plugins.enable(entry.id, selection: target)
        model.setSidebarVisibility(false, for: service, in: first)
        _ = try await model.plugins.remove(entry.id)
        XCTAssertTrue(model.sidebarVisible(service, in: first), "A global uninstall also clears the hidden preference")

        // Interrupted global removal can finish during startup before any runtime exists.
        model.setSidebarVisibility(false, for: service, in: first)
        model.setSidebarVisibility(false, for: .tab(.application), in: first)
        let recovered = model.store.pluginLibrary
        model.store.pluginLibrary = nil
        model.reconcileRecoveredSidebarItems()
        XCTAssertFalse(model.sidebarVisible(service, in: first), "Unreadable is not a confirmed removal")
        var pending = entry
        pending.state = .removing
        pending.pendingAccounts = [second.id]
        var partial = PluginLibrary()
        partial.plugins = [pending]
        model.store.pluginLibrary = partial
        model.setSidebarVisibility(false, for: service, in: second)
        model.reconcileRecoveredSidebarItems()
        XCTAssertTrue(model.sidebarVisible(service, in: first), "This environment has finished cleanup")
        XCTAssertFalse(model.sidebarVisible(service, in: second), "The pending environment keeps its preference")
        model.store.pluginLibrary = recovered
        model.reconcileRecoveredSidebarItems()
        XCTAssertTrue(model.sidebarVisible(service, in: second))
        XCTAssertFalse(model.sidebarVisible(.tab(.application), in: first))
    }

    func testExtensionsCardHidesWhenAccountHasNoKeyAndShowsWhenKeyExistsOrFaults() async throws {
        let (model, paths, _) = try makeModel(accounts: [
            ("acct1", .fixedNode, Self.diskA),
            ("acct2", .fixedNode, Self.diskA),
        ])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let rt1 = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("acct1"))))
        let rt2 = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("acct2"))))
        let (archive, _) = try makePluginArchive(id: Self.pluginID, in: paths)
        let entry = try await model.plugins.addLocal(archive.path)

        // Globally cached, neither account has a key -> hidden for both.
        XCTAssertFalse(ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt1.plugins.settings, preview: nil))
        XCTAssertFalse(ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt2.plugins.settings, preview: nil))

        // Enable for acct1 -> shown for acct1, still hidden for acct2.
        _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: rt1.id.rawValue))
        XCTAssertTrue(ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt1.plugins.settings, preview: nil))
        XCTAssertFalse(ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt2.plugins.settings, preview: nil))

        // Disable for acct1 -> key still exists (enabled: false), so still shown for acct1.
        _ = try await model.plugins.disable(entry.id, selection: .init(accountFlag: rt1.id.rawValue))
        XCTAssertTrue(ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt1.plugins.settings, preview: nil))

        // Remove from acct1 -> key deleted, hidden again.
        _ = try await model.plugins.remove(entry.id, from: .init(accountFlag: rt1.id.rawValue))
        XCTAssertFalse(ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt1.plugins.settings, preview: nil))

        // Corrupt acct2 plugins.json -> fault must never be hidden.
        try FileOps.writeAtomically(Data("{".utf8), to: paths.accountPluginsFile(rt2.id), mode: 0o600)
        rt2.plugins.refreshListeners()
        XCTAssertTrue(ExtensionsCard.isShown(library: model.store.pluginLibrary, settings: rt2.plugins.settings, preview: nil))

        // A service page names the file that failed: this account's settings, or the shared library.
        XCTAssertEqual(ExtensionsCardSpec.unreadableText(library: model.store.pluginLibrary), "扩展设置无法读取")
        XCTAssertEqual(ExtensionsCardSpec.unreadableText(library: nil), "无法读取已安装的扩展")

        // Library nil -> unreadable fault must never be hidden.
        XCTAssertTrue(ExtensionsCard.isShown(library: nil, settings: .missing, preview: nil))
    }

    func testDesktopRowVisibleHidesCachedOnlyAndShowsAccountStates() async throws {
        let (model, paths, _) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let rt = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("acct1"))))

        try await seedCachedDesktopApp(model: model, paths: paths, diskIDs: [Self.diskA])

        // Cached on host only, not installed in acct1: desktopRow stays non-nil (for firstInstall flow),
        // while desktopRowVisible is false (overview hides it).
        let row = try XCTUnwrap(model.desktopRow(for: rt))
        XCTAssertEqual(row.spec.open, .firstInstall)
        XCTAssertFalse(model.sidebarExtensions(for: rt, services: model.sidebarServices(for: rt)).hasRows)
        XCTAssertFalse(model.desktopRowVisible(for: rt))

        // The row gives the same power wording as the switch.
        rt.setVMStateForTesting(.stopping)
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.text, "正在关机…")
        rt.stopWedged = true
        XCTAssertEqual(model.desktopRow(for: rt)?.spec.text, "关机未完成，请重启 cchouse")
        rt.stopWedged = false
        rt.setVMStateForTesting(.stopped)

        // desktopActions present -> visible.
        model.desktopActions[ObjectIdentifier(rt)] = .init(work: .installing)
        XCTAssertTrue(model.desktopRowVisible(for: rt))
        model.desktopActions[ObjectIdentifier(rt)] = nil
        XCTAssertFalse(model.desktopRowVisible(for: rt))

        // Reinstall marker -> visible.
        model.markDesktopReinstall(rt.id)
        XCTAssertTrue(model.desktopRowVisible(for: rt))
    }

    // MARK: - ExtensionsSheet orchestration

    func testSheetCapturesTargetAccountAndFallsBackToZeroAccountModeOnDelete() async throws {
        let (model, _, _) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let rt = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("acct1"))))
        model.selectedID = rt.id

        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        XCTAssertTrue(model.extensionsCatalog.targetAccount === rt)
        model.setSidebarVisibility(false, for: .tab(.application), in: rt)
        model.setSidebarVisibility(false, for: .service(Self.pluginID), in: rt)
        model.delete(rt)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while model.runtime(rt.id) != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.sidebarVisible(.tab(.application), in: rt))
        XCTAssertTrue(model.sidebarVisible(.service(Self.pluginID), in: rt))
        XCTAssertNil(model.extensionsCatalog.targetAccount,
                     "Deleting the target account while the sheet is open must fall back to 0-account mode")
    }

    /// Issue #588: finishing work on one environment leaves the page of another one alone.
    func testDeleteAndResetOnlyReturnToOverviewForTheSelectedEnvironment() async throws {
        for (action, staysSelected) in [("delete", false), ("delete", true), ("reset", false), ("reset", true)] {
            let label = "\(action), still selected: \(staysSelected)"
            let (model, _, _) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA), ("acct2", .fixedNode, Self.diskA)])
            defer { model.plugins.cancelRecovery(); model.shutdownControl() }
            model.store.availableBytes = { _ in 1 << 40 }
            let target = model.runtimes[0], other = model.runtimes[1]
            var restarted = false
            for rt in [target, other] {
                rt.onStartVMForTesting = { _, _, completion in
                    restarted = true
                    completion?(.success(()))
                    return true
                }
            }
            // Hold the shutdown open: that is when the user switches environments.
            var finishStop: (() -> Void)?
            target.vmState = .running
            target.onStopForTesting = { finishStop = $0 }
            model.selectedID = target.id
            if action == "delete" { model.delete(target) } else { model.reset(target) }
            if !staysSelected { model.selectedID = other.id }
            model.tab = .browser
            try XCTUnwrap(finishStop, label)()
            if action == "delete" { try await waitUntil { model.runtime(target.id) == nil } }
            else { try await waitUntil { restarted && target.operation == nil } }
            XCTAssertNil(model.dialog, label)
            XCTAssertTrue(model.selected === (action == "delete" || !staysSelected ? other : target), label)
            XCTAssertEqual(model.tab, staysSelected ? .overview : .browser, label)
        }
    }

    /// Issue #588: the low-space banner already occupies the one banner slot.
    func testDegradedBannerYieldsToHostSpaceBanner() throws {
        let (model, _, _) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let rt = model.runtimes[0]
        model.selectedID = rt.id
        let attempt = rt.beginStartAttempt(mode: rt.mode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: attempt, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: attempt, desktopReady: true)
        rt.setNetConnectedForTesting(true)
        rt.networkDegraded = true
        model.store.availableBytes = { _ in 1 << 40 }
        _ = model.refreshHostDiskSpace()
        XCTAssertTrue(BrowserView.showsDegradedBanner(for: rt, in: model))

        model.store.availableBytes = { _ in 3 << 30 }
        _ = model.refreshHostDiskSpace()
        guard case .hostSpace = WorkspaceBanner.pick(for: rt, baseNeedsSetup: model.baseNeedsSetup,
                                                     hostSpace: model.hostDiskSpaceWarning) else {
            return XCTFail("fixture: the space banner is on screen")
        }
        XCTAssertFalse(BrowserView.showsDegradedBanner(for: rt, in: model))
    }

    func testServiceInstallUncachedDownloadsThenEnablesWhileOpenAndSkipsEnableWhenClosed() async throws {
        let (model, paths, _) = try makeModel(accounts: [
            ("acct1", .fixedNode, Self.diskA),
            ("acct2", .fixedNode, Self.diskA),
        ])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let rt1 = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("acct1"))))
        let rt2 = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("acct2"))))
        let (archive, sha) = try makePluginArchive(id: Self.pluginID, in: paths)
        let archiveData = try Data(contentsOf: archive)
        let indexData = try signedPluginIndex(id: Self.pluginID, sha256: sha, size: archiveData.count)
        let pluginArtifacts = PluginArtifactStore(
            paths: paths,
            keys: [signer.publicKey],
            https: PluginHTTPS(testProtocol: Origin.self),
            now: { Self.now }
        )
        model.extensionsCatalog.artifactsOverride = pluginArtifacts

        let holdDownload = OSAllocatedUnfairLock(initialState: false)
        Origin.set { req in
            if req.url?.lastPathComponent == "index-v2.json" || req.url?.lastPathComponent == "index.json" {
                return (200, [:], indexData)
            }
            while holdDownload.withLock({ $0 }) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            return (200, [:], archiveData)
        }

        // Case 1: Sheet stays open on acct1 -> downloads AND auto-enables for acct1.
        model.selectedID = rt1.id
        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        model.extensionsCatalog.load()
        try await waitUntil {
            if case .loaded = model.extensionsCatalog.listing { return true }
            return false
        }
        model.extensionsCatalog.install(Self.pluginID)
        try await waitUntil {
            model.extensionsCatalog.installing[Self.pluginID] == nil
                && model.store.pluginLibrary?.plugins.contains(where: { $0.id == Self.pluginID }) == true
        }
        try await waitUntil {
            if case .available(let s) = rt1.plugins.settings { return s.plugins[Self.pluginID]?.enabled == true }
            return false
        }
        XCTAssertNil(model.extensionsCatalog.notice)

        // Case 2: Switch to acct2 (already cached) -> install enables directly without re-downloading.
        model.sheet = nil
        model.selectedID = rt2.id
        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        var downloadHit = false
        Origin.set { req in
            if req.url?.lastPathComponent == "index-v2.json" || req.url?.lastPathComponent == "index.json" {
                return (200, [:], indexData)
            }
            downloadHit = true
            return (200, [:], archiveData)
        }
        model.extensionsCatalog.install(Self.pluginID)
        try await waitUntil {
            if case .available(let s) = rt2.plugins.settings { return s.plugins[Self.pluginID]?.enabled == true }
            return false
        }
        XCTAssertFalse(downloadHit, "Cached service extension must enable directly without re-downloading")

        // Case 3: Uncached download where sheet closes before download finishes -> keeps cache, does NOT enable.
        model.sheet = nil
        _ = try await model.plugins.remove(Self.pluginID)
        XCTAssertEqual(model.store.pluginLibrary?.plugins.count, 0)
        holdDownload.withLock { $0 = true }
        Origin.set { req in
            if req.url?.lastPathComponent == "index-v2.json" || req.url?.lastPathComponent == "index.json" {
                return (200, [:], indexData)
            }
            while holdDownload.withLock({ $0 }) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            return (200, [:], archiveData)
        }
        model.selectedID = rt1.id
        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        model.extensionsCatalog.load()
        try await waitUntil {
            if case .loaded = model.extensionsCatalog.listing { return true }
            return false
        }
        model.extensionsCatalog.install(Self.pluginID)
        XCTAssertNotNil(model.extensionsCatalog.installing[Self.pluginID])
        model.sheet = nil // Close sheet before download completes
        holdDownload.withLock { $0 = false }
        try await waitUntil {
            model.extensionsCatalog.installing[Self.pluginID] == nil
                && model.store.pluginLibrary?.plugins.contains(where: { $0.id == Self.pluginID }) == true
        }
        // Give any stray task a moment to verify it does NOT write a key.
        try await Task.sleep(for: .milliseconds(50))
        if case .available(let s1) = AccountPluginSettings.read(rt1.id, in: paths) {
            XCTAssertNil(s1.plugins[Self.pluginID], "Closing sheet mid-download must not auto-enable")
        }
    }

    func testServiceEnableFailureShowsNoticeAndLeavesNoDirtyKey() async throws {
        let (model, paths, _) = try makeModel(accounts: [("acct1", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let rt1 = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("acct1"))))
        let (archive, _) = try makePluginArchive(id: Self.pluginID, in: paths)
        _ = try await model.plugins.addLocal(archive.path)

        model.selectedID = rt1.id
        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        let busyPermit = try XCTUnwrap(rt1.beginOperation(.restart))
        defer { rt1.finishOperation(busyPermit) }

        model.extensionsCatalog.install(Self.pluginID)
        try await waitUntil { model.extensionsCatalog.notice != nil }
        XCTAssertTrue(model.extensionsCatalog.notice?.text.hasPrefix("安装失败：") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.accountPluginsFile(rt1.id).path))
    }

    func testUpgradeEntryBlocksColdDownloadAndRechecksNetwork() async throws {
        let (model, _, _) = try makeModel(accounts: [("example", .hostDirect, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let rt = try XCTUnwrap(model.runtimes.first)
        let apps = model.extensionsCatalog.applications
        let index = try DesktopAppIndex.verify(signedDesktopIndex(serial: 1, diskIDs: [Self.diskA]),
                                               keys: [signer.publicKey], now: Self.now)
        apps.apply(index: index, hostVersion: "0.1.36")
        XCTAssertEqual(apps.visibleSpec(for: rt)?.rows.first?.action, .install)
        for mode in [NetworkMode.offline, .fixedNode] {
            rt.config.network = mode
            rt.config.proxy = mode == .fixedNode ? .pendingBinding(for: rt.id) : nil
            let row = try XCTUnwrap(apps.visibleSpec(for: rt)?.rows.first)
            XCTAssertEqual(row.detail, DesktopAppUX.binding)
            XCTAssertEqual(row.action, .installDisabled(DesktopAppUX.binding))
            apps.install(target: rt)
            XCTAssertNil(apps.progress)
            apps.cancelDownload()
        }
    }

    func testUpgradeEntryCancellationKeepsUpdateBusyUntilCompletion() throws {
        let (model, _, _) = try makeModel(accounts: [])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        let catalog = model.extensionsCatalog
        let token = catalog.beginTrackedDownload(id: Self.pluginID, updating: true, initialProgress: "0 MB")
        catalog.cancelDownload(Self.pluginID)
        XCTAssertNotNil(catalog.updating[Self.pluginID])
        XCTAssertTrue(catalog.finishTrackedDownload(id: Self.pluginID, token: token))
        XCTAssertNil(catalog.updating[Self.pluginID])
    }

    func testReviewDesktopSidebarWaitsForChoiceAndUncachedUpdateHasNoRemoval() async throws {
        let (model, paths, _) = try makeModel(accounts: [("example", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let rt = try XCTUnwrap(model.runtimes.first)
        model.selectedID = rt.id
        model.store.availableBytes = { _ in 1 << 40 }
        var starts = 0
        rt.onStartVMForTesting = { _, _, _ in starts += 1; return true }
        try await seedCachedDesktopApp(model: model, paths: paths, diskIDs: [Self.diskA], cache: false)
        var record = try DesktopAppRegistration(disk: DesktopDiskIdentity(disk: paths.disk(rt.id)), neverAdmitted: false)
        record.apps = [.init(version: "1.0", digest: Self.diskA)]
        try record.write(in: paths.accountDir(rt.id), root: paths.root)
        rt.desktopApps.refreshRegistration()
        let apps = model.extensionsCatalog.applications
        await model.store.desktopCatalog.backgroundRefreshTask?.value
        apps.apply(index: try XCTUnwrap(model.store.desktopCatalog.index), hostVersion: "0.1.36")
        XCTAssertFalse(apps.hasCachedBundle)
        let row = try XCTUnwrap(apps.visibleSpec(for: rt)?.rows.first)
        XCTAssertEqual(row.actionTitle, "更新…")
        XCTAssertNil(row.secondaryActionTitle)
        model.desktopPreview = .init(account: rt.id, installed: true, window: false)
        let running = try XCTUnwrap(apps.visibleSpec(for: rt)?.rows.first)
        XCTAssertEqual(running.action, .install)
        XCTAssertTrue(running.detail.contains("退出后可更新"))
        model.desktopPreview = nil
        XCTAssertTrue(try XCTUnwrap(model.desktopRow(for: rt)).spec.canUpdate)
        model.setTab(.application)
        XCTAssertEqual(model.visibleTab, .application)
        XCTAssertEqual(starts, 0)
        model.setTab(.overview)
        let window = SidebarKeyWindow(model: model)
        defer { window.close() }
        window.clickOverview()
        for _ in 0..<3 { await window.press(.down) }
        await window.press(.enter)
        XCTAssertEqual(model.visibleTab, .application)
        XCTAssertEqual(starts, 0)
        XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)])
        XCTAssertNil(model.dialog)
        try window.pressWorkspaceUpdate(model: model, rt: rt)
        guard case .desktopOpen(let prompt) = model.dialog else { return XCTFail("Expected update confirmation") }
        XCTAssertTrue(prompt.runtime === rt)
        XCTAssertFalse(prompt.allowCurrent)
        XCTAssertEqual(prompt.currentVersion, "1.0")
        XCTAssertEqual(prompt.selection.app.version, "1:2.0~rc1-1")
    }

    func testUpgradeEntryRunningDesktopShowsUpdateAfterExit() async throws {
        let (model, paths, _) = try makeModel(accounts: [("example", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let rt = try XCTUnwrap(model.runtimes.first)
        model.selectedID = rt.id
        try await seedCachedDesktopApp(model: model, paths: paths, diskIDs: [Self.diskA])
        for window in [true, false] {
            model.desktopPreview = .init(account: rt.id, installed: true, window: window)
            let spec = try XCTUnwrap(model.desktopRow(for: rt)?.spec)
            XCTAssertEqual(spec.text, "退出后可更新")
            XCTAssertFalse(spec.canUpdate)
            let app = try XCTUnwrap(model.extensionsCatalog.applications.visibleSpec(for: rt)?.rows.first)
            XCTAssertEqual(app.detail, "版本 1.0.0 → 1:2.0~rc1-1 · 退出后可更新")
            XCTAssertEqual(app.action, .remove)
            XCTAssertNil(app.secondaryActionTitle)
            XCTAssertNil(model.desktopCoordinator.availableUpdate(for: rt))
        }
    }

    func testUpgradeEntryDesktopPromptAfterDismissRequiresSameTarget() async throws {
        let (model, paths, _) = try makeModel(accounts: [("example", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let rt = try XCTUnwrap(model.runtimes.first)
        model.selectedID = rt.id
        try await seedCachedDesktopApp(model: model, paths: paths, diskIDs: [Self.diskA])
        var record = try DesktopAppRegistration(disk: DesktopDiskIdentity(disk: paths.disk(rt.id)), neverAdmitted: false)
        record.apps = [.init(version: "1.0", digest: Self.diskA)]
        try record.write(in: paths.accountDir(rt.id), root: paths.root)
        rt.desktopApps.refreshRegistration()
        let apps = model.extensionsCatalog.applications
        let row = try XCTUnwrap(model.desktopRow(for: rt)?.spec)
        XCTAssertEqual(row.open, .current)
        XCTAssertTrue(row.canUpdate)
        let item = try XCTUnwrap(apps.visibleSpec(for: rt)?.rows.first)
        XCTAssertEqual(item.detail, "版本 1.0 → 1:2.0~rc1-1")
        XCTAssertEqual(item.actionTitle, "更新…")
        XCTAssertEqual(item.secondaryActionTitle, "移除")
        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        rt.setVMStateForTesting(.starting)
        XCTAssertFalse(apps.handoffUpdate(for: rt))
        XCTAssertEqual(apps.notice?.text, "环境状态已变化，请重试")
        XCTAssertNotNil(model.sheet)
        XCTAssertNil(model.pendingAfterSheetDismiss)
        rt.setVMStateForTesting(.stopped)
        model.sheet = nil
        XCTAssertNil(apps.notice)
        for change in ["selection", "stopping", "none", "target"] {
            model.toast = nil
            XCTAssertTrue(model.presentGlobalSheet(.extensions))
            XCTAssertTrue(apps.handoffUpdate(for: rt))
            XCTAssertNil(apps.notice)
            XCTAssertNil(model.sheet)
            XCTAssertNil(model.dialog)
            if change == "selection" { model.selectedID = nil }
            if change == "stopping" { rt.setVMStateForTesting(.stopping) }
            if change == "target" { model.desktopHostVersion = { "invalid" } }
            model.runPendingAfterSheetDismiss()
            if change == "none" {
                XCTAssertNil(model.toast)
                guard case .desktopOpen(let prompt) = model.dialog else { return XCTFail("No update prompt") }
                XCTAssertFalse(prompt.allowCurrent)
                XCTAssertEqual(prompt.currentVersion, "1.0")
                XCTAssertEqual(prompt.selection.app.version, "1:2.0~rc1-1")
                model.dialog = nil
            } else {
                XCTAssertNil(model.dialog)
                XCTAssertEqual(model.toast?.message, change == "target" ? "应用列表已更新" : "环境状态已变化，请重试")
            }
            rt.setVMStateForTesting(.stopped)
            model.selectedID = rt.id
        }
        model.desktopHostVersion = { "0.1.36" }
        model.desktopActions[ObjectIdentifier(rt)] = .init(failure: .upgrade)
        model.requestDesktopOpen(rt)
        guard case .desktopOpen(let retry) = model.dialog else { return XCTFail("No retry prompt") }
        XCTAssertTrue(retry.allowCurrent)
        model.dialog = nil
        model.desktopActions[ObjectIdentifier(rt)] = nil
        var ledger = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.appIndexStateFile)) as? [String: Any])
        ledger["revoked"] = [["id": DesktopGuest.appID, "version": "1.0"]]
        try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: ledger), to: paths.appIndexStateFile, mode: 0o600)
        model.store.desktopCatalog.reload()
        model.requestDesktopOpen(rt)
        XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)])
        if case .desktopOpen(let prompt) = model.dialog { XCTAssertFalse(prompt.allowCurrent) }
        model.acceptDesktopOpen(retry, install: false)
        XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)])
    }

    func testDesktopHandoffClosesSheetSwitchesTabAndEntersDesktopOpenDialog() async throws {
        let (model, paths, _) = try makeModel(accounts: [
            ("fixed1", .fixedNode, Self.diskA),
            ("offline1", .offline, Self.diskA),
        ])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let fixed = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("fixed1"))))
        let offline = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("offline1"))))

        try await seedCachedDesktopApp(model: model, paths: paths, diskIDs: [Self.diskA])

        // 1. Eligible (.firstInstall) account: handoff queues post-dismiss callback, closes sheet,
        // does NOT set dialog before dismiss finishes; invoking dismiss switches to overview and opens .desktopOpen.
        model.selectedID = fixed.id
        model.setTab(.terminal, byUser: false)
        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        XCTAssertTrue(model.extensionsCatalog.applications.handoffFirstInstall(for: fixed))
        XCTAssertNil(model.sheet)
        XCTAssertNil(model.dialog, "Must wait for sheet onDismiss before presenting .desktopOpen alert")
        XCTAssertEqual(model.tab, .terminal, "Tab switch happens in onDismiss callback")
        XCTAssertNotNil(model.pendingAfterSheetDismiss)

        model.runPendingAfterSheetDismiss()
        XCTAssertNil(model.pendingAfterSheetDismiss)
        XCTAssertEqual(model.tab, .overview)
        if case .desktopOpen(let prompt)? = model.dialog {
            XCTAssertEqual(prompt.runtime.id, fixed.id)
            XCTAssertEqual(prompt.kind, .firstInstall)
        } else {
            XCTFail("Expected .desktopOpen dialog after sheet onDismiss")
        }

        // 2. Non-.firstInstall account (offline): handoff returns false, keeps sheet open and queues no callback.
        model.dialog = nil
        model.selectedID = offline.id
        model.setTab(.browser, byUser: false)
        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        XCTAssertFalse(model.extensionsCatalog.applications.handoffFirstInstall(for: offline))
        XCTAssertNotNil(model.sheet, "Non-.firstInstall account must not close the extensions sheet")
        XCTAssertNil(model.pendingAfterSheetDismiss)
        XCTAssertEqual(model.tab, .browser)
        XCTAssertNil(model.dialog)

        // 3. Stopped account with startRefusal (e.g. concurrent operation): must not close sheet or queue callback.
        model.sheet = nil
        model.selectedID = fixed.id
        model.setTab(.terminal, byUser: false)
        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        let busyPermit = try XCTUnwrap(fixed.beginOperation(.exportBackup))
        XCTAssertNotNil(fixed.powerControl.startRefusal)
        XCTAssertFalse(model.extensionsCatalog.applications.handoffFirstInstall(for: fixed))
        XCTAssertNotNil(model.sheet, "Account with startRefusal must not close the extensions sheet")
        XCTAssertNil(model.pendingAfterSheetDismiss)
        XCTAssertNil(model.dialog)
        fixed.finishOperation(busyPermit)

        // 4. Missing valid DesktopArtifactStore.Selection (e.g. incompatible host version): must not close sheet.
        model.desktopHostVersion = { "dev" }
        XCTAssertNil(model.desktopFirstInstallTarget(for: fixed))
        XCTAssertFalse(model.extensionsCatalog.applications.handoffFirstInstall(for: fixed))
        XCTAssertNotNil(model.sheet, "Missing selection must not close the extensions sheet")
        XCTAssertNil(model.pendingAfterSheetDismiss)
        model.desktopHostVersion = { "0.1.36" }

        // 5. No open extensions sheet: must return false and queue no callback.
        model.sheet = nil
        XCTAssertFalse(model.extensionsCatalog.applications.handoffFirstInstall(for: fixed))
        XCTAssertNil(model.pendingAfterSheetDismiss)
    }

    func testDesktopDownloadAutoHandoffOnlyWhileSheetOpenAndTargetUnchanged() async throws {
        let (model, paths, _) = try makeModel(accounts: [("fixed1", .fixedNode, Self.diskA)])
        defer { model.plugins.cancelRecovery(); model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let fixed = try XCTUnwrap(model.runtime(try XCTUnwrap(AccountID("fixed1"))))

        let mA = try manifestData(baseDiskID: Self.diskA)
        let dA = DesktopAppRules.digest(mA)
        let env = try signedDesktopIndex(serial: 1, diskIDs: [Self.diskA])
        model.store.desktopCatalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )
        let accepted = try model.store.desktopCatalog.artifacts.accept(env)
        model.store.desktopCatalog.reload()

        let hold = OSAllocatedUnfairLock(initialState: true)
        Origin.set { req in
            if req.url?.lastPathComponent == dA + ".json" { return (200, [:], mA) }
            if req.url?.lastPathComponent == "index.json" { return (200, [:], env) }
            while hold.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.01) }
            return (200, [:], Self.desktopArtifact)
        }

        // Case 1: Sheet closes before desktop download finishes -> keeps cache, no auto-prompt.
        model.selectedID = fixed.id
        model.setTab(.terminal, byUser: false)
        XCTAssertTrue(model.presentGlobalSheet(.extensions))
        await model.store.desktopCatalog.backgroundRefreshTask?.value
        model.extensionsCatalog.applications.apply(index: accepted, hostVersion: "0.1.36")
        model.extensionsCatalog.applications.install(target: fixed, sessionID: model.extensionsCatalog.sheetSessionID)
        XCTAssertNotNil(model.extensionsCatalog.applications.progress)
        model.sheet = nil
        hold.withLock { $0 = false }
        try await waitUntil { model.extensionsCatalog.applications.progress == nil && model.extensionsCatalog.applications.hasCachedBundle }
        XCTAssertNil(model.dialog, "Closing sheet mid-download must not auto-prompt desktop confirmation")
        XCTAssertEqual(model.tab, .terminal)

        // Case 2: Fresh model without cache, start download while sheet stays open -> auto-handoff closes sheet, switches to overview, opens .desktopOpen.
        let (model2, paths2, _) = try makeModel(accounts: [("fixed1", .fixedNode, Self.diskA)])
        defer { model2.plugins.cancelRecovery(); model2.shutdownControl() }
        await model2.store.desktopCatalog.startupSweep?.value
        let fixed2 = try XCTUnwrap(model2.runtime(try XCTUnwrap(AccountID("fixed1"))))
        model2.store.desktopCatalog.artifacts = DesktopArtifactStore(
            paths: paths2,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )
        let accepted2 = try model2.store.desktopCatalog.artifacts.accept(env)
        model2.store.desktopCatalog.reload()
        model2.selectedID = fixed2.id
        model2.setTab(.terminal, byUser: false)
        XCTAssertTrue(model2.presentGlobalSheet(.extensions))
        await model2.store.desktopCatalog.backgroundRefreshTask?.value
        model2.extensionsCatalog.applications.apply(index: accepted2, hostVersion: "0.1.36")
        model2.extensionsCatalog.applications.install(target: fixed2, sessionID: model2.extensionsCatalog.sheetSessionID)
        try await waitUntil { model2.extensionsCatalog.applications.progress == nil && model2.sheet == nil }
        XCTAssertNil(model2.dialog, "Auto-handoff must defer .desktopOpen until sheet onDismiss")
        XCTAssertNotNil(model2.pendingAfterSheetDismiss)
        model2.runPendingAfterSheetDismiss()
        XCTAssertNil(model2.pendingAfterSheetDismiss)
        XCTAssertEqual(model2.tab, .overview)
        if case .desktopOpen(let prompt)? = model2.dialog {
            XCTAssertEqual(prompt.runtime.id, fixed2.id)
            XCTAssertEqual(prompt.kind, .firstInstall)
        } else {
            XCTFail("Expected .desktopOpen dialog after download finished and sheet dismissed")
        }
    }

    // MARK: - Fixtures

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Timed out waiting for condition")
    }

    private func makeTempDir(prefix: String) -> URL {
        let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        roots.append(dir)
        return dir
    }

    private func makeModel(accounts: [(String, NetworkMode, String)],
                           home: URL? = nil) throws -> (AppModel, CCHPaths, AccountStore) {
        _ = NSApplication.shared
        let root = makeTempDir(prefix: "cch-ext463")
        let paths = CCHPaths(root: root)
        let hostActivation = home.map { PluginHostActivation(paths: paths, home: $0) }
        let store = AccountStore(paths: paths, secrets: MemorySecretStore(), hostActivation: hostActivation)
        try store.prepareDirectories()
        let media = Data("base fixture".utf8)
        let sha256 = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        try media.write(to: paths.baseDisk)
        try media.write(to: paths.baseEFI)
        try BaseManifest(
            version: "13.20261204.1",
            diskID: Self.diskA,
            diskSHA256: sha256,
            diskSize: UInt64(media.count),
            efiSHA256: sha256
        ).encoded().write(to: paths.baseManifest)
        for (rawID, mode, diskID) in accounts {
            let id = try XCTUnwrap(AccountID(rawID))
            let proxy: AccountConfig.Proxy? = mode == .fixedNode
                ? .init(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                        keychainRef: AccountConfig.keychainRef(for: id))
                : nil
            try store.save(AccountConfig(
                id: id, displayName: rawID, macAddress: "02:11:22:33:44:55",
                cpus: 2, memoryMiB: 2048, network: mode, proxy: proxy,
                machineIdB64: "AAAA", baseDiskID: diskID
            ))
            let diskURL = paths.disk(id)
            try Data(count: 4096).write(to: diskURL)
            try Data(count: 4096).write(to: paths.efi(id))
            try DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: diskURL), neverAdmitted: false)
                .write(in: paths.accountDir(id), root: paths.root)
        }
        let model = try AppModel(paths: paths, secrets: store.secrets, hostActivation: hostActivation)
        model.desktopHostVersion = { "0.1.36" }
        return (model, paths, store)
    }

    private func makePluginArchive(id: String, in paths: CCHPaths, hostEligible: Bool = false) throws -> (URL, String) {
        let staging = makeTempDir(prefix: "cch-pkg")
        let binDir = staging.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let bin = binDir.appendingPathComponent(id)
        try Self.elf.write(to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        let http: [String: Any] = hostEligible
            ? [
                "methods": ["POST"],
                "path_prefixes": ["/v1/"],
                "response_types": ["text/event-stream"],
                "extra_request_headers": ["anthropic-version"],
            ]
            : [
                "methods": ["GET"],
                "path_prefixes": ["/v1/"],
                "response_types": ["text/plain"],
            ]
        let manifestObj: [String: Any] = [
            "schema": 0,
            "id": id,
            "name": id == Self.pluginID ? "Hello HTTP" : "Other HTTP",
            "version": "0.1.0",
            "description": "测试扩展",
            "arch": "linux-arm64",
            "entry": "bin/\(id)",
            "health": ["path": "/healthz"],
            "capabilities": hostEligible ? ["http", "sse"] : ["http"],
            "http": http,
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: .sortedKeys)
        let manifest = staging.appendingPathComponent("plugin.json")
        try manifestData.write(to: manifest)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifest.path)
        let archive = makeTempDir(prefix: "cch-tar").appendingPathComponent("\(id).tar.gz")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        var env = ProcessInfo.processInfo.environment
        env["COPYFILE_DISABLE"] = "1"
        proc.environment = env
        proc.arguments = ["--format", "ustar", "-czf", archive.path, "-C", staging.path, "plugin.json", "bin/\(id)"]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        let sha = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
        return (archive, sha)
    }

    private func signedPluginIndex(id: String, sha256: String, size: Int) throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: [
            "format": "cchouse-plugin-index",
            "version": 1,
            "serial": 1,
            "issued_at": Self.issuedAtString,
            "expires_at": Self.expiresAtString,
            "plugins": [[
                "id": id,
                "name": "Hello HTTP",
                "version": "0.1.0",
                "description": "测试扩展",
                "sha256": sha256,
                "size": size,
                "url": "https://github.com/nana-fox/cchouse-plugins/releases/download/v0.1.0/\(id).tar.gz",
            ]],
        ], options: .sortedKeys)
        let sig = try signer.signature(for: Data("cchouse-plugin-index-v1\0".utf8) + payload)
        let keyID = String(DesktopAppRules.digest(signer.publicKey.rawRepresentation).prefix(16))
        return try JSONSerialization.data(withJSONObject: [
            "payload": DesktopAppRules.base64URL(payload),
            "signatures": [[
                "key_id": keyID,
                "sig": DesktopAppRules.base64URL(sig),
            ]],
        ])
    }

    private func seedCachedDesktopApp(model: AppModel, paths: CCHPaths, diskIDs: [String], cache: Bool = true) async throws {
        let mA = try manifestData(baseDiskID: Self.diskA)
        let dA = DesktopAppRules.digest(mA)
        let env = try signedDesktopIndex(serial: 1, diskIDs: diskIDs)
        model.store.desktopCatalog.artifacts = DesktopArtifactStore(
            paths: paths,
            https: PluginHTTPS(testProtocol: Origin.self),
            keys: [signer.publicKey],
            now: { Self.now },
            downloadRetryDelays: [.zero]
        )
        let accepted = try model.store.desktopCatalog.artifacts.accept(env)
        model.store.desktopCatalog.reload()
        Origin.set { req in
            if req.url?.lastPathComponent == dA + ".json" { return (200, [:], mA) }
            if req.url?.lastPathComponent == "index.json" { return (200, [:], env) }
            return (200, [:], Self.desktopArtifact)
        }
        guard cache else { return }
        let sel = try model.store.desktopCatalog.artifacts.selection(index: accepted, baseDiskID: Self.diskA, hostVersion: "0.1.36")
        try await model.store.desktopCatalog.cache(sel)
    }

    private func manifestData(baseDiskID: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "app_id": DesktopGuest.appID,
            "app_version": "1:2.0~rc1-1",
            "base_disk_id": baseDiskID,
            "architecture": "arm64",
            "packages": [[
                "name": DesktopGuest.appID,
                "version": "1:2.0~rc1-1",
                "architecture": "arm64",
                "size": Self.desktopArtifact.count,
                "sha256": Self.desktopPkgDigest,
            ]],
            "base_packages": [],
            "ext4_peak_bytes": 1_073_741_824,
            "ext4_peak_inodes": 4096,
            "apfs_growth_bytes": 1_200_000_000,
            "keyring_sha256": String(repeating: "c", count: 64),
        ], options: .sortedKeys)
    }

    private func signedDesktopIndex(serial: Int, diskIDs: [String]) throws -> Data {
        let variants: [[String: Any]] = try diskIDs.map { diskID in
            let manifest = try manifestData(baseDiskID: diskID)
            return [
                "base_disk_id": diskID,
                "architecture": "arm64",
                "manifest_sha256": DesktopAppRules.digest(manifest),
                "manifest_size": manifest.count,
                "artifacts": [[
                    "sha256": Self.desktopPkgDigest,
                    "size": Self.desktopArtifact.count,
                    "url": Self.desktopPkgURL,
                ]],
            ]
        }
        let app: [String: Any] = [
            "id": DesktopGuest.appID,
            "name": "Claude Desktop",
            "version": "1:2.0~rc1-1",
            "min_app_version": "0.0.0",
            "variants": variants,
        ]
        let payload = try JSONSerialization.data(withJSONObject: [
            "format": "cchouse-desktop-app-index",
            "version": 1,
            "serial": serial,
            "issued_at": Self.issuedAtString,
            "expires_at": Self.expiresAtString,
            "apps": [app],
            "revoked": [],
        ], options: .sortedKeys)
        let signature = try signer.signature(for: Data("cchouse-desktop-app-index-v1\0".utf8) + payload)
        return try JSONSerialization.data(withJSONObject: [
            "payload": DesktopAppRules.base64URL(payload),
            "signatures": [[
                "key_id": DesktopAppRules.keyID(signer.publicKey),
                "sig": DesktopAppRules.base64URL(signature),
            ]],
        ])
    }

    private final class Origin: URLProtocol, @unchecked Sendable {
        typealias Handler = (URLRequest) throws -> (Int, [String: String], Data)
        private static let lock = NSLock()
        private static var handle: Handler?
        static func set(_ handler: Handler?) { lock.withLock { handle = handler } }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let req = request
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let handler = try XCTUnwrap(Self.lock.withLock { Self.handle })
                    let (status, supplied, bytes) = try handler(req)
                    var headers = supplied
                    headers["Content-Length"] = String(bytes.count)
                    let response = try XCTUnwrap(HTTPURLResponse(
                        url: try XCTUnwrap(req.url),
                        statusCode: status,
                        httpVersion: "HTTP/1.1",
                        headerFields: headers
                    ))
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocol(self, didLoad: bytes)
                    self.client?.urlProtocolDidFinishLoading(self)
                } catch {
                    self.client?.urlProtocol(self, didFailWithError: error)
                }
            }
        }
    }
}

/// Hosts the real sidebar and delivers events to it directly. SwiftUI only routes focus in an ordered window, so it is
/// ordered behind everything, fully transparent and click-through. It never activates the app.
@MainActor
private final class SidebarKeyWindow {
    enum Key: UInt16 {
        case down = 125, up = 126, enter = 36, space = 49

        var characters: String {
            switch self {
            case .down: String(UnicodeScalar(NSDownArrowFunctionKey)!)
            case .up: String(UnicodeScalar(NSUpArrowFunctionKey)!)
            case .enter: "\r"
            case .space: " "
            }
        }
    }

    private final class Window: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeKey: Bool { true }
    }

    private let window: Window

    init(model: AppModel) {
        window = Window(contentRect: CGRect(x: 0, y: 0, width: 220, height: 600), styleMask: [.titled],
                        backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SidebarView().environmentObject(model))
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        settle()
    }

    func close() { window.close() }

    /// Exercise the actual button, including its visibility and action, without activating the app.
    func pressWorkspaceUpdate(model: AppModel, rt: AccountRuntime) throws {
        let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApp.perform(selector, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApp.perform(selector, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let host = NSHostingView(rootView: DesktopAppWorkspace(rt: rt).environmentObject(model))
        window.setContentSize(NSSize(width: 720, height: 600))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        settle()
        var buttons: [AnyObject] = []
        func visit(_ node: AnyObject, depth: Int) {
            guard depth < 40 else { return }
            if node.accessibilityRole?() == .button, (node.accessibilityLabel?() ?? node.accessibilityTitle?()) == "更新…" {
                buttons.append(node)
            }
            for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject, depth: depth + 1) }
        }
        visit(host, depth: 0)
        XCTAssertEqual(buttons.count, 1)
        let button = try XCTUnwrap(buttons.first)
        XCTAssertTrue(button.accessibilityPerformPress?() ?? false)
        settle()
    }

    func settle() {
        for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// A click on 「概览」, the row just below the environment name.
    func clickOverview() {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: 100, y: 525), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: 1, pressure: 1) else { return XCTFail("mouse event") }
            window.sendEvent(event)
        }
        settle()
    }

    func press(_ key: Key, beforeSettling: () -> Void = {}) async {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: key == .down || key == .up ? [.function, .numericPad] : [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: key.characters,
                                               charactersIgnoringModifiers: key.characters, isARepeat: false,
                                               keyCode: key.rawValue) else { return XCTFail("key event") }
            window.sendEvent(event)
        }
        beforeSettling()
        // A nested run loop alone cannot drain navigation queued on the main queue.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        settle()
    }
}

/// A real suite leaves an empty plist in ~/Library/Preferences even after its domain is removed.
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
    override func dictionaryRepresentation() -> [String: Any] { values }
}

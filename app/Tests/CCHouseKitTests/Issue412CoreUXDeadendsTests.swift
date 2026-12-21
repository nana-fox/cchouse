import AppKit
import CCHCore
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class Issue412CoreUXDeadendsTests: XCTestCase {
    private var roots: [URL] = []
    private let signer = Curve25519.Signing.PrivateKey()
    nonisolated private static let now = DesktopAppRules.date("2026-12-10T12:00:00Z")!
    private static let diskA = String(repeating: "a", count: 64)
    private static let diskB = String(repeating: "b", count: 64)
    private static let artifact = Data("desktop deb payload\n".utf8)
    private static let pkgDigest = DesktopAppRules.digest(artifact)
    private static let pkgURL = "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/example.deb"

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

    // MARK: - M-09: pickFolder uses host window sheet instead of nil/runModal

    func testPickFolderUsesMainWindowSheetByDefault() throws {
        let appModel = try source("AppModel.swift")
        let section = try XCTUnwrap(appModel.components(separatedBy: "func pickFolder(for rt: AccountRuntime").last?
            .components(separatedBy: "static let folderChooserAccessMessage").first)
        XCTAssertFalse(section.contains("chooseFolder(for: rt, in: nil)"),
                       "pickFolder must not pass window: nil and trigger blocking NSOpenPanel.runModal()")
        XCTAssertTrue(section.contains("hostHooks.mainWindow()"),
                      "pickFolder must default to the host's main window for non-blocking sheet presentation")
    }

    // MARK: - M-10: Terminal foreground process guard + OSC 7 cwd sync

    func testTerminalOSC7UpdatesCurrentDirectory() {
        var sv: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        let ours = sv[0], peer = sv[1]
        defer { Darwin.close(peer) }
        let session = TerminalSession(runtime: nil)
        defer { session.close() }
        session.adopt(fd: ours, owner: nil, release: { Darwin.close(ours) }, cwd: nil)
        session.hostCurrentDirectoryUpdate(source: session.view, directory: "file://cchouse/home/claude/share/my%20app")
        XCTAssertEqual(session.cwd, "/home/claude/share/my app")

        session.hostCurrentDirectoryUpdate(source: session.view, directory: "file://cchouse/home/claude")
        XCTAssertNil(session.cwd, "Guest home directory normalizes to nil (~)")
        XCTAssertTrue(session.cwdIsHome, "home is remembered so a reopen does not land in the default project")

        // #549: OSC 7 belongs to the live connection; an ended view cannot move the directory.
        session.close()
        session.hostCurrentDirectoryUpdate(source: session.view, directory: "file://cchouse/tmp")
        XCTAssertNil(session.cwd)
    }

    func testTerminalChangeDirectoryRefusesInjectionWhenForegroundTUIActive() throws {
        var sv: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        let ours = sv[0], peer = sv[1]
        defer { Darwin.close(peer) }
        _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)

        let session = TerminalSession(runtime: nil)
        defer { session.close() }
        session.cwd = "/home/claude/share"
        session.adopt(fd: ours, owner: nil, release: { Darwin.close(ours) }, cwd: "/home/claude/share")
        _ = drainFrames(from: peer, count: 1) // consume open frame

        // Enter alternate screen buffer via real PTY data frame (as vim / less / htop / TUI apps do).
        let altOn = PTYFrame(.data, Data("\u{1b}[?1049h".utf8)).encoded()
        _ = altOn.withUnsafeBytes { write(peer, $0.baseAddress!, altOn.count) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(session.requestChangeDirectory("/home/claude/share/proj"), .copyCommand("cd '/home/claude/share/proj'"),
                       "changeDirectory must not blindly inject cd into an active TUI")
        XCTAssertEqual(session.cwd, "/home/claude/share", "cwd must remain unchanged when injection is refused")
        XCTAssertTrue(drainFrames(from: peer, count: 1, timeout: 0.25).isEmpty,
                      "No cd bytes may be written to PTY while a foreground TUI is active")

        // #549: an idle-looking shell is no different: its input line is unknown, nothing is typed.
        let altOff = PTYFrame(.data, Data("\u{1b}[?1049l".utf8)).encoded()
        _ = altOff.withUnsafeBytes { write(peer, $0.baseAddress!, altOff.count) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(session.changeDirectory("/home/claude/share/proj"))
        XCTAssertEqual(session.cwd, "/home/claude/share")
        XCTAssertTrue(drainFrames(from: peer, count: 1, timeout: 0.25).isEmpty)
    }

    func testAppModelChangeTerminalDirectoryCopiesCommandAndShowsToastWhenBusy() throws {
        let (model, _, _) = try makeModel(baseDiskID: Self.diskA, accounts: [("term1", Self.diskA)])
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.runtimes.first)

        var sv: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sv), 0)
        let ours = sv[0], peer = sv[1]
        defer { Darwin.close(peer); rt.terminal.close() }
        _ = fcntl(peer, F_SETFL, fcntl(peer, F_GETFL) | O_NONBLOCK)
        rt.terminal.cwd = "/home/claude/share"
        rt.terminal.adopt(fd: ours, owner: nil, release: { Darwin.close(ours) }, cwd: "/home/claude/share")
        _ = drainFrames(from: peer, count: 1)

        // Simulate Claude Code / Kitty keyboard protocol active.
        let kittyOn = PTYFrame(.data, Data("\u{1b}[>1u".utf8)).encoded()
        _ = kittyOn.withUnsafeBytes { write(peer, $0.baseAddress!, kittyOn.count) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("untouched", forType: .string)
        XCTAssertEqual(model.changeTerminalDirectory("/home/claude/share/app", in: rt), .copyCommand("cd '/home/claude/share/app'"))
        XCTAssertEqual(rt.terminal.cwd, "/home/claude/share")
        // #549: copying is the user's explicit choice in the menu, never automatic.
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "untouched")
        model.copyTerminalDirectoryCommand("cd '/home/claude/share/app'")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "cd '/home/claude/share/app'")
        XCTAssertTrue(model.toast?.message.contains("已复制 cd 命令") == true)
    }

    // MARK: - M-11: Running-state non-disconnect lastError visibility

    func testWorkspaceViewDoesNotMuteRunningStateLastError() throws {
        let root = try source("UI/RootView.swift")
        let workspace = try XCTUnwrap(root.components(separatedBy: "struct WorkspaceView: View").last?
            .components(separatedBy: "private var workspaceToolbar").first)
        XCTAssertFalse(workspace.contains("error: rt.vmState == .stopped ? rt.lastError : nil"),
                       "Running-state non-disconnect rt.lastError must not be muted behind vmState == .stopped")
    }

    // MARK: - M-12: GuestSurfaceOverlay reuse & DesktopAppWorkspace remedy / blocked text

    func testDesktopAppWorkspaceReusesGuestSurfaceOverlayAndRendersRemedy() throws {
        let desktop = try source("UI/DesktopAppWorkspace.swift")
        let tabs = try source("UI/Tabs.swift")
        XCTAssertTrue(tabs.contains("struct GuestSurfaceOverlay"), "Tabs.swift must expose shared GuestSurfaceOverlay")
        XCTAssertTrue(desktop.contains("GuestSurfaceOverlay"), "DesktopAppWorkspace must reuse GuestSurfaceOverlay")
        XCTAssertTrue(desktop.contains("row.spec.remedy"), "DesktopAppWorkspace must render row.spec.remedy when blocked")
        XCTAssertFalse(desktop.contains("if rt.vmState != .stopped {\n                        Text(row.spec.text)"),
                       "DesktopAppWorkspace must not hide row.spec.text/note when stopped and open == .disabled")
    }

    // MARK: - M-13: Base setup recovery entry when accounts exist but !baseAvailable

    func testWorkspaceAndPreferencesExposeBaseSetupRecoveryWhenMissingBase() throws {
        let root = try source("UI/RootView.swift")
        let prefs = try source("UI/PreferencesSheet.swift")
        XCTAssertTrue(root.contains("openBaseSetup") || root.contains(".baseSetup"),
                      "WorkspaceView must provide a recovery entry to open .baseSetup when baseNeedsSetup")
        XCTAssertTrue(prefs.contains("准备系统组件") && (prefs.contains("openBaseSetup") || prefs.contains(".baseSetup")),
                      "PreferencesSheet must offer a recovery button when baseNeedsSetup is true")
    }

    // MARK: - M-14 + #406 P2 + M-46 preview auto-refresh

    func testZeroAccountsShowsCreateAccountFirstInsteadOfUnsupported() throws {
        let (model, _, _) = try makeModel(baseDiskID: Self.diskA, accounts: [])
        defer { model.shutdownControl() }

        let index = try DesktopAppIndex.verify(signedIndex(serial: 1, diskIDs: [Self.diskA]),
                                               keys: [signer.publicKey], now: Self.now)
        let applications = model.extensionsCatalog.applications
        applications.apply(index: index, hostVersion: "0.1.35")
        guard case .loaded(let items) = applications.listing else {
            return XCTFail("Expected loaded listing")
        }
        XCTAssertEqual(items.first?.block, .unsupported("新建环境后可安装"),
                       "0 accounts with compatible base disk must guide user to create an account, not say 暂无兼容版本")
    }

    func testLegacyOnlyAccountsShowMigrationGuidanceInsteadOfUnsupported() throws {
        let (model, _, _) = try makeModel(baseDiskID: Self.diskA, accounts: [("ancient", nil)])
        defer { model.shutdownControl() }

        let index = try DesktopAppIndex.verify(signedIndex(serial: 1, diskIDs: [Self.diskA]),
                                               keys: [signer.publicKey], now: Self.now)
        let applications = model.extensionsCatalog.applications
        applications.apply(index: index, hostVersion: "0.1.35")
        guard case .loaded(let items) = applications.listing else {
            return XCTFail("Expected loaded listing")
        }
        XCTAssertNotEqual(items.first?.block, .unsupported(DesktopAppUX.unsupported),
                          "Legacy-only accounts must show migration guidance rather than 暂无兼容版本")

        let legacyRow = DesktopAppRowSpec.derive(.init(environment: DesktopAppUX.legacy))
        XCTAssertEqual(legacyRow.remedy, .exportBackup, "Legacy overview row should offer exportBackup migration remedy")
        XCTAssertNotNil(legacyRow.note, "Legacy overview row should explain backup-and-restore migration")
    }

    func testStartupAndObservedReclaimRetainAutoUpgradableTargetBaseDiskID() async throws {
        let root = URL(fileURLWithPath: "/tmp/cch412-retain-\(UUID().uuidString.prefix(8))")
        roots.append(root)
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()

        let media = Data("base-b".utf8)
        let sha = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        try media.write(to: paths.baseDisk)
        try media.write(to: paths.baseEFI)
        try BaseManifest(version: "13.20261215.1", diskID: Self.diskB, diskSHA256: sha,
                         diskSize: UInt64(media.count), efiSHA256: sha).encoded().write(to: paths.baseManifest)

        // Legacy auto-upgradable account: baseVersion 13.20261204.1, valid baseDiskSHA256, nil baseDiskID.
        let id = try XCTUnwrap(AccountID("legacy1"))
        try store.save(AccountConfig(
            id: id, displayName: "Legacy", macAddress: "02:11:22:33:44:55",
            cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
            machineIdB64: "AAAA", baseVersion: "13.20261204.1", baseDiskSHA256: sha, baseDiskID: nil
        ))
        let diskURL = paths.disk(id)
        try Data(count: 4096).write(to: diskURL)
        try DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: diskURL), neverAdmitted: false)
            .write(in: paths.accountDir(id), root: paths.root)

        // Pre-cache bundle for target base disk B (before user clicks 安装并打开).
        let mB = try manifestData(baseDiskID: Self.diskB)
        let dB = DesktopAppRules.digest(mB)
        let env = try signedIndex(serial: 1, diskIDs: [Self.diskB])
        Origin.set { request in
            if request.url?.lastPathComponent == dB + ".json" { return (200, [:], mB) }
            if request.url?.lastPathComponent == "index.json" { return (200, [:], env) }
            return (200, [:], Self.artifact)
        }
        let artifacts = DesktopArtifactStore(paths: paths, https: PluginHTTPS(testProtocol: Origin.self),
                                             keys: [signer.publicKey], now: { Self.now }, downloadRetryDelays: [.zero])
        let accepted = try artifacts.accept(env)
        let selB = try artifacts.selection(index: accepted, baseDiskID: Self.diskB, hostVersion: "0.1.35")
        try await artifacts.cache(selB)
        XCTAssertEqual(try artifacts.library().entries.first?.bundles.map(\.digest), [dB])

        // Simulate app restart: new DesktopAppCatalog runs startupSweep.
        let restartedCatalog = DesktopAppCatalog(paths: paths)
        await restartedCatalog.startupSweep?.value
        XCTAssertEqual(restartedCatalog.library?.entries.first?.bundles.map(\.digest), [dB],
                       "Startup orphan sweep must retain target base disk bundle for auto-upgradable legacy accounts")

        // Also verify handleObservedDiskIDsChanged retains target base disk ID for attached auto-upgradable account.
        let manifestFile = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
        let bundledManifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: manifestFile))
        let patchedJSON = try XCTUnwrap(String(data: Data(contentsOf: manifestFile), encoding: .utf8))
            .replacingOccurrences(of: bundledManifest.diskID, with: Self.diskB)
        let targetManifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(patchedJSON.utf8))
        let restartedStore = AccountStore(paths: paths, secrets: MemorySecretStore())
        let config = try XCTUnwrap(restartedStore.loadAll().first)
        let rt = AccountRuntime(config: config, store: restartedStore)
        rt.upgradeManifest = { targetManifest }
        restartedCatalog.attach(rt)
        XCTAssertTrue(restartedCatalog.retainedDiskIDs().contains(Self.diskB))
        restartedCatalog.handleObservedDiskIDsChanged()
        _ = await restartedCatalog.orphanReclamationTask?.value
        XCTAssertEqual(restartedCatalog.library?.entries.first?.bundles.map(\.digest), [dB],
                       "handleObservedDiskIDsChanged must retain target base disk bundle for auto-upgradable accounts")
    }

    func testPreviewModeDisablesDesktopCatalogAutoRefresh() {
        XCTAssertFalse(DesktopAppCatalog.defaultAutoRefreshEnabled(environment: ["CCH_UI_PREVIEW": "1"], isUnderTest: false),
                       "CCH_UI_PREVIEW=1 must disable live background catalog auto-refresh")
        XCTAssertTrue(DesktopAppCatalog.defaultAutoRefreshEnabled(environment: [:], isUnderTest: false))
        XCTAssertFalse(DesktopAppCatalog.defaultAutoRefreshEnabled(environment: [:], isUnderTest: true))
    }

    // MARK: - M-15: NodeSheet domain link check allows immediate click without silent dead-button wait

    func testNodeSheetAllowsImmediateCheckOnUnresolvedDomainLink() throws {
        let (model, _, _) = try makeModel(baseDiskID: Self.diskA, accounts: [])
        defer { model.shutdownControl() }

        let wizard = NodeWizard(model: model, kind: .new, prefill: nil)
        wizard.netMode = .fixedNode
        wizard.exit = "socks5://proxy.example.com:1080"

        // Right after paste (before 450ms debounce & DoH complete), the primary check button must NOT be silently disabled.
        let footer = NodeSheetPage(wizard: wizard).footer()
        XCTAssertEqual(footer.primary?.disabled, false,
                       "Valid domain proxy link must allow immediate click/Enter on 检测 instead of silent disabled wait")
    }

    func testNodeWizardResolvesDomainInlineDuringRunCheckAndFailsStepOneCleanly() async throws {
        let (model, _, _) = try makeModel(baseDiskID: Self.diskA, accounts: [])
        defer { model.shutdownControl() }

        let wizard = NodeWizard(model: model, kind: .new, prefill: nil)
        wizard.netMode = .fixedNode
        wizard.exit = "socks5://unresolved.example.com:1080"
        struct ResolveFail: Error, CustomStringConvertible { let description = "nxdomain" }
        wizard.resolveDialIP = { _ in throw ResolveFail() }

        wizard.runCheck()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while wizard.phase == .checking, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed(let message) = wizard.phase else {
            return XCTFail("Expected Step 1 failure when inline DialIP resolution fails, got \(wizard.phase)")
        }
        XCTAssertTrue(message.contains("unresolved.example.com"), message)
        XCTAssertEqual(wizard.steps[0], .failed("找不到服务器"))
    }

    // MARK: - Helpers

    private func source(_ relative: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/\(relative)").standardizedFileURL
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func drainFrames(from peer: Int32, count: Int, timeout: TimeInterval = 2) -> [PTYFrame] {
        var decoder = PTYFrameDecoder()
        var out: [PTYFrame] = []
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        let end = Date().addingTimeInterval(timeout)
        while out.count < count && Date() < end {
            let n = read(peer, &buf, buf.count)
            if n > 0 { out += (try? decoder.feed(Data(buf[0..<n]))) ?? []; continue }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return out
    }

    private func makeModel(baseDiskID: String, accounts: [(String, String?)]) throws -> (AppModel, CCHPaths, AccountStore) {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp/cch412-\(UUID().uuidString.prefix(8))")
        roots.append(root)
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let media = Data("base fixture".utf8)
        let sha256 = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        try media.write(to: paths.baseDisk)
        try media.write(to: paths.baseEFI)
        try BaseManifest(
            version: "13.20261204.1",
            diskID: baseDiskID,
            diskSHA256: sha256,
            diskSize: UInt64(media.count),
            efiSHA256: sha256
        ).encoded().write(to: paths.baseManifest)
        let claudeDir = paths.claudeVersionsDir.appendingPathComponent("2.1.1")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try FileOps.writeAtomically(media, to: claudeDir.appendingPathComponent("claude"), mode: 0o700)
        try Data("2.1.1\n".utf8).write(to: paths.claudeCurrentFile)
        for (rawID, diskID) in accounts {
            let id = try XCTUnwrap(AccountID(rawID))
            try store.save(AccountConfig(
                id: id, displayName: rawID, macAddress: "02:11:22:33:44:55",
                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                machineIdB64: "AAAA", baseDiskID: diskID
            ))
            let diskURL = paths.disk(id)
            try Data(count: 4096).write(to: diskURL)
            try DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: diskURL), neverAdmitted: false)
                .write(in: paths.accountDir(id), root: paths.root)
        }
        let model = try AppModel(paths: paths, secrets: store.secrets)
        return (model, paths, store)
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
                "size": Self.artifact.count,
                "sha256": Self.pkgDigest
            ]],
            "base_packages": [],
            "ext4_peak_bytes": 1_073_741_824,
            "ext4_peak_inodes": 4096,
            "apfs_growth_bytes": 1_200_000_000,
            "keyring_sha256": String(repeating: "c", count: 64)
        ], options: .sortedKeys)
    }

    private func signedIndex(serial: Int, diskIDs: [String]) throws -> Data {
        let variants: [[String: Any]] = try diskIDs.map { diskID in
            let manifest = try manifestData(baseDiskID: diskID)
            return [
                "base_disk_id": diskID,
                "architecture": "arm64",
                "manifest_sha256": DesktopAppRules.digest(manifest),
                "manifest_size": manifest.count,
                "artifacts": [[
                    "sha256": Self.pkgDigest,
                    "size": Self.artifact.count,
                    "url": Self.pkgURL
                ]]
            ]
        }
        let app: [String: Any] = [
            "id": DesktopGuest.appID,
            "name": "Desktop",
            "version": "1:2.0~rc1-1",
            "min_app_version": "0.1.21",
            "variants": variants
        ]
        let payload = try JSONSerialization.data(withJSONObject: [
            "format": "cchouse-desktop-app-index",
            "version": 1,
            "serial": serial,
            "issued_at": "2026-12-10T00:00:00Z",
            "expires_at": "2026-12-11T00:00:00Z",
            "apps": [app],
            "revoked": []
        ], options: .sortedKeys)
        let signature = try signer.signature(for: Data("cchouse-desktop-app-index-v1\0".utf8) + payload)
        return try JSONSerialization.data(withJSONObject: [
            "payload": DesktopAppRules.base64URL(payload),
            "signatures": [[
                "key_id": DesktopAppRules.keyID(signer.publicKey),
                "sig": DesktopAppRules.base64URL(signature)
            ]]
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

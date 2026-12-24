import AppKit
import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class Issue421UIPolishA11yTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "cch421") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func source(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/\(relativePath)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: 1. Shared folders (M-49)

    func testFolderRowCanonicalSamePathAndFourUnavailableStates() throws {
        // /tmp -> /private/tmp canonicalization must agree on both left & right when samePath is enabled.
        let left = FolderPolicy.display("/tmp")
        let right = FolderRow.guestDisplayPath(rawGuestPath: "/tmp", samePath: true)
        XCTAssertEqual(left, right, "samePath left/right display must use the same canonicalized path")
        XCTAssertEqual(FolderRow.guestDisplayPath(rawGuestPath: "/home/claude/share/demo", samePath: false), "~/share/demo")

        // All 4 FolderUnavailable states must produce visible badges (including .samePathPending(nil) and .notMounted).
        let states: [AccountRuntime.FolderUnavailable] = [
            .missing,
            .needsReauthorization("目录已变化"),
            .samePathPending(nil),
            .samePathPending("映射失败"),
            .notMounted,
        ]
        for state in states {
            let badge = try XCTUnwrap(FolderRow.unavailableBadge(for: state), "Missing badge for \(state)")
            XCTAssertFalse(badge.label.isEmpty)
        }
        XCTAssertNil(FolderRow.unavailableBadge(for: nil))
        XCTAssertEqual(FolderRow.unavailableBadge(for: .needsReauthorization("changed"))?.isError, true)
        XCTAssertEqual(FolderRow.unavailableBadge(for: .notMounted)?.isError, false)

        let tabs = try source("CCHouseKit/UI/Tabs.swift")
        XCTAssertTrue(tabs.contains("在访达中显示"), "FolderRow contextMenu must include Reveal in Finder")
        XCTAssertTrue(tabs.contains("重新授权…"), "FolderRow contextMenu must include Reauthorize action")
    }

    // MARK: 2. SidebarRow contextMenu (M-50)

    func testSidebarRowContextMenuReusesMoreMenuSpecAndGuardsGlobalSheet() {
        let power = PowerControlSpec(vmState: .running, lifecycleRefusal: nil)
        let spec = MoreMenuSpec.derive(power: power, operationStatus: nil, cliInstalled: true,
                                       showsDefaultControls: true, isDefault: false,
                                       baseAvailable: true, baseWorking: false)
        let entries = SidebarRow.contextMenuEntries(from: spec)
        let actions = entries.compactMap { entry -> MoreMenuSpec.Action? in
            if case .item(let item) = entry { return item.action }
            return nil
        }
        XCTAssertTrue(actions.contains(.copyCommand))
        XCTAssertTrue(actions.contains(.setDefault))
        XCTAssertTrue(actions.contains(.rename))
        XCTAssertTrue(actions.contains(.restart))
        XCTAssertTrue(actions.contains(.exportBackup))
        XCTAssertTrue(actions.contains(.reset))
        XCTAssertTrue(actions.contains(.delete))
        XCTAssertFalse(actions.contains(.extensions), "Global sheet entries belong in MoreMenu, not account row contextMenu")
        XCTAssertFalse(actions.contains(.preferences), "Global sheet entries belong in MoreMenu, not account row contextMenu")
        XCTAssertTrue(entries.contains(.separator))

        let renameItem = MoreMenuSpec.Item(action: .rename, title: "重命名…")
        XCTAssertTrue(SidebarRow.contextMenuItemEnabled(renameItem, canPresentGlobalSheet: true))
        XCTAssertFalse(SidebarRow.contextMenuItemEnabled(renameItem, canPresentGlobalSheet: false))
        XCTAssertFalse(SidebarRow.powerMenuEnabled(powerRefusal: nil, canPresentGlobalSheet: false))
        XCTAssertTrue(SidebarRow.powerMenuEnabled(powerRefusal: nil, canPresentGlobalSheet: true))
    }

    // MARK: 3. NodeSheet & ExtensionsSheet (M-51)

    func testNodeSheetFailedRetryBuildingStagesAndRelayCollapseGuard() throws {
        let root = try makeTempDir("cch421-node")
        let model = try AppModel(paths: CCHPaths(root: root))
        defer { model.shutdownControl() }

        let wizard = NodeWizard(model: model, kind: .new, prefill: "socks5://user:pass@198.51.100.10:1080")
        wizard.phase = .failed("连接超时")
        let page = NodeSheetPage(wizard: wizard)
        let failedFooter = page.footer()
        XCTAssertEqual(failedFooter.primary?.title, "重试", "Failed NodeSheet footer must offer primary 重试 action")
        XCTAssertEqual(failedFooter.leading?.title, "返回")
        XCTAssertEqual(failedFooter.secondary?.title, "取消")

        XCTAssertFalse(NodeWizard.buildingCreateStage.isEmpty)
        XCTAssertFalse(NodeWizard.buildingStartStage.isEmpty)
        XCTAssertNotEqual(NodeWizard.buildingCreateStage, NodeWizard.buildingStartStage)

        let nodeSource = try source("CCHouseKit/UI/NodeSheet.swift")
        XCTAssertTrue(nodeSource.contains("disabled(wizard.frontNeedsAttention)"),
                      "Relay disclosure toggle must indicate non-collapsible state while frontNeedsAttention is true")
    }

    func testExtensionsSheetSupportsDownloadCancelAndEmptyState() throws {
        let root = try makeTempDir("cch421-ext")
        let model = try AppModel(paths: CCHPaths(root: root))
        defer { model.shutdownControl() }

        // DesktopExtensionsCatalog must expose cancelDownload() clearing in-flight progress cleanly.
        let apps = model.extensionsCatalog.applications
        apps.cancelDownload()
        XCTAssertNil(apps.progress)
        XCTAssertNil(apps.notice)

        // ExtensionsCatalog must expose cancelDownload(_:) and isolate cancel-and-restart tokens so a stale
        // unwinding task cannot wipe a restarted download's progress state.
        let staleToken = model.extensionsCatalog.beginTrackedDownload(id: "example", updating: false, initialProgress: "0.0 / 5.0 MB")
        model.extensionsCatalog.cancelDownload("example")
        XCTAssertTrue(model.extensionsCatalog.installing.isEmpty)
        let freshToken = model.extensionsCatalog.beginTrackedDownload(id: "example", updating: false, initialProgress: "1.0 / 5.0 MB")
        XCTAssertFalse(model.extensionsCatalog.finishTrackedDownload(id: "example", token: staleToken),
                       "Stale cancelled download token must not clear a restarted download")
        XCTAssertEqual(model.extensionsCatalog.installing["example"], "1.0 / 5.0 MB")
        XCTAssertTrue(model.extensionsCatalog.finishTrackedDownload(id: "example", token: freshToken))
        XCTAssertTrue(model.extensionsCatalog.installing.isEmpty)

        let extSource = try source("CCHouseKit/UI/ExtensionsSheet.swift")
        XCTAssertTrue(extSource.contains("暂无可用扩展"), "ExtensionsSheet must show empty state text when loaded with 0 rows")
    }

    func testFolderRowPlanReauthorizationGuardsRemovedDuplicateAndSensitiveConsent() throws {
        let base = try makeTempDir("cch421-reauth")
        let fakeHome = base.appendingPathComponent("home", isDirectory: true)
        let dataRoot = base.appendingPathComponent("data", isDirectory: true)
        let projA = fakeHome.appendingPathComponent("projA", isDirectory: true)
        let projB = fakeHome.appendingPathComponent("projB", isDirectory: true)
        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        let awsDir = fakeHome.appendingPathComponent(".aws", isDirectory: true)
        for dir in [fakeHome, dataRoot, projA, projB, sshDir, awsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let snapA = try FolderPolicy.inspect(projA.path)
        let snapB = try FolderPolicy.inspect(projB.path)
        let snapSSH = try FolderPolicy.inspect(sshDir.path)
        let snapAWS = try FolderPolicy.inspect(awsDir.path)

        let existingA = AccountConfig.SharedFolder(id: "proj-a", hostPath: snapA.realPath,
                                                   guestMount: "\(FolderPolicy.guestShareRoot)/projA",
                                                   identity: snapA.identity, sensitiveAck: false)
        let existingB = AccountConfig.SharedFolder(id: "proj-b", hostPath: snapB.realPath,
                                                   guestMount: "\(FolderPolicy.guestShareRoot)/projB",
                                                   identity: snapB.identity, sensitiveAck: false)
        let existingAWS = AccountConfig.SharedFolder(id: "proj-aws", hostPath: snapAWS.realPath,
                                                     guestMount: "\(FolderPolicy.guestShareRoot)/aws",
                                                     identity: snapAWS.identity, sensitiveAck: true)

        // 1. Folder removed while NSOpenPanel was open.
        XCTAssertEqual(
            FolderPolicy.planReauthorization(existing: existingA, picked: snapA, in: [existingB],
                                          shareRoot: FolderPolicy.guestShareRoot, samePath: false,
                                          dataRoot: dataRoot.path, home: fakeHome.path),
            .folderRemoved
        )

        // 2. Picking a directory already shared by another entry.
        XCTAssertEqual(
            FolderPolicy.planReauthorization(existing: existingA, picked: snapB, in: [existingA, existingB],
                                          shareRoot: FolderPolicy.guestShareRoot, samePath: false,
                                          dataRoot: dataRoot.path, home: fakeHome.path),
            .alreadyInList
        )

        // 3. Picking a DIFFERENT sensitive directory must NOT carry over previous sensitiveAck.
        XCTAssertEqual(
            FolderPolicy.planReauthorization(existing: existingAWS, picked: snapSSH, in: [existingAWS],
                                          shareRoot: FolderPolicy.guestShareRoot, samePath: false,
                                          dataRoot: dataRoot.path, home: fakeHome.path),
            .needsSensitiveConfirmation(.sensitive("~/.ssh"))
        )

        // 4. Reauthorizing the SAME sensitive directory preserves prior sensitiveAck.
        let sameSensitive = FolderPolicy.planReauthorization(existing: existingAWS, picked: snapAWS, in: [existingAWS],
                                                          shareRoot: FolderPolicy.guestShareRoot, samePath: false,
                                                          dataRoot: dataRoot.path, home: fakeHome.path)
        if case .replace(let replaced, let updated) = sameSensitive {
            XCTAssertEqual(replaced.count, 1)
            XCTAssertTrue(updated.sensitiveAck)
            XCTAssertEqual(updated.shareName, "aws")
        } else {
            XCTFail("Expected .replace for same sensitive path, got \(sameSensitive)")
        }

        // 5. Reauthorizing a normal directory resets sensitiveAck to false.
        let normal = FolderPolicy.planReauthorization(existing: existingAWS, picked: snapA, in: [existingAWS],
                                                   shareRoot: FolderPolicy.guestShareRoot, samePath: false,
                                                   dataRoot: dataRoot.path, home: fakeHome.path)
        if case .replace(_, let updated) = normal {
            XCTAssertFalse(updated.sensitiveAck)
        } else {
            XCTFail("Expected .replace for normal path, got \(normal)")
        }

        let blocked = try FolderPolicy.inspectInPlace(rawPath: FolderPolicy.normalize(dataRoot.path))
        let denied = FolderPolicy.makeFolder(blocked, existing: [], sensitiveAck: true)
        XCTAssertEqual(
            FolderPolicy.planReauthorization(existing: denied, picked: blocked, in: [denied],
                                          shareRoot: FolderPolicy.guestShareRoot, samePath: false,
                                          dataRoot: dataRoot.path, home: fakeHome.path),
            .blocked(FolderPolicy.Warning.dataDirectory.message)
        )

        let unacked = FolderPolicy.makeFolder(snapSSH, existing: [])
        let fresh = try FolderPolicy.inspectInPlace(rawPath: unacked.hostPath)
        func plan(_ confirmation: FolderPolicy.Warning?) -> FolderPolicy.ReauthorizeDecision {
            FolderPolicy.planReauthorization(existing: unacked, picked: fresh, in: [unacked],
                                          shareRoot: FolderPolicy.guestShareRoot, samePath: false,
                                          dataRoot: dataRoot.path, home: fakeHome.path, confirmedWarning: confirmation)
        }
        XCTAssertEqual(plan(nil), .needsSensitiveConfirmation(.sensitive("~/.ssh")))
        guard case .replace(_, let confirmed) = plan(.sensitive("~/.ssh")) else {
            return XCTFail("Expected explicit confirmation to allow replacement")
        }
        XCTAssertTrue(confirmed.sensitiveAck)

        // Resolving the old path now must not transfer consent to a symlink target.
        try FileManager.default.removeItem(at: awsDir)
        try FileManager.default.createSymbolicLink(at: awsDir, withDestinationURL: sshDir)
        let redirected = FolderPolicy.planReauthorization(existing: existingAWS, picked: snapSSH, in: [existingAWS],
                                                        shareRoot: FolderPolicy.guestShareRoot, samePath: false,
                                                        dataRoot: dataRoot.path, home: fakeHome.path)
        guard case .needsSensitiveConfirmation = redirected else { return XCTFail("Consent followed a link") }
    }

    // MARK: 4. Built-in Terminal (M-52)

    func testTerminalFontZoomPersistenceConnectingAndReconnectHint() throws {
        let suiteName = "cch421.term.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pref = TerminalFontPreference(defaults: defaults)
        XCTAssertEqual(pref.size, TerminalFontPreference.defaultSize)
        pref.zoomIn()
        XCTAssertEqual(pref.size, TerminalFontPreference.defaultSize + 1)

        // Persisted across instances.
        let reloaded = TerminalFontPreference(defaults: defaults)
        XCTAssertEqual(reloaded.size, TerminalFontPreference.defaultSize + 1)

        for _ in 0..<40 { reloaded.zoomIn() }
        XCTAssertEqual(reloaded.size, TerminalFontPreference.range.upperBound)
        for _ in 0..<40 { reloaded.zoomOut() }
        XCTAssertEqual(reloaded.size, TerminalFontPreference.range.lowerBound)
        reloaded.reset()
        XCTAssertEqual(reloaded.size, TerminalFontPreference.defaultSize)

        let failureBanner = TerminalSession.connectionFailureText("timeout")
        XCTAssertTrue(failureBanner.contains("「新开终端」"), "Connection failure must name the explicit 新开终端 action (#549)")
        XCTAssertFalse(failureBanner.contains("回车"), "Enter no longer reconnects (#549)")

        let tabs = try source("CCHouseKit/UI/Tabs.swift")
        XCTAssertTrue(tabs.contains("maxWidth: 360"), "TerminalDirectoryMenu popover must cap maxWidth to 360")
        XCTAssertTrue(tabs.contains("正在连接终端…"), "Terminal tab must surface connecting state")
    }

    // MARK: 5. Restore backup dropzone (M-53)

    func testRestoreBackupDropValidationAndFormDropTarget() throws {
        let dir = try makeTempDir("cch421-drop")
        let validFile = dir.appendingPathComponent("work.cchbackup")
        try Data("backup".utf8).write(to: validFile)
        let wrongExt = dir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: wrongExt)
        let spoofedDir = dir.appendingPathComponent("fake.cchbackup", isDirectory: true)
        try FileManager.default.createDirectory(at: spoofedDir, withIntermediateDirectories: true)

        XCTAssertEqual(try RestoreBackupSheet.validateDroppedBackupURL(validFile).get(), validFile)
        XCTAssertThrowsError(try RestoreBackupSheet.validateDroppedBackupURL(wrongExt).get())
        XCTAssertThrowsError(try RestoreBackupSheet.validateDroppedBackupURL(spoofedDir).get(),
                             "Directory ending in .cchbackup must be rejected")

        let backupSource = try source("CCHouseKit/UI/BackupSheets.swift")
        XCTAssertTrue(backupSource.contains("isDropTargeted"), "RestoreBackupSheet must highlight drop target")
    }

    // MARK: 6. Semantic colors, alignment, VoiceOver & destructive role (M-54, M-55, M-56)

    func testSemanticBannersAlignmentAccessibilityAndDestructiveRole() throws {
        let tabs = try source("CCHouseKit/UI/Tabs.swift")
        XCTAssertTrue(tabs.contains("failed ? Palette.dangerBg : Palette.infoBg"),
                      "ClaudeCodeBanner must switch to dangerBg when failed")
        XCTAssertTrue(tabs.contains("failed ? Palette.dangerBorder : Palette.infoBorder"),
                      "ClaudeCodeBanner must switch to dangerBorder when failed")

        let extCard = try source("CCHouseKit/UI/ExtensionsCard.swift")
        XCTAssertTrue(extCard.contains("Palette.natBg") && extCard.contains("Palette.natBorder"),
                      "hostGuidanceBanner must use warning/nat semantic background and border")

        let rootView = try source("CCHouseKit/UI/RootView.swift")
        XCTAssertTrue(rootView.contains(".gated(.network, by: rt.overview)"),
                      "DisconnectBanner 更换 button must be gated by .network")
        XCTAssertTrue(rootView.contains("NSAccessibility.post("),
                      "ToastView must announce messages via NSAccessibility")
        XCTAssertTrue(rootView.contains("setToastHovered"),
                      "ToastView must pause auto-dismiss while hovering an undo toast")

        let prefs = try source("CCHouseKit/UI/PreferencesSheet.swift")
        XCTAssertTrue(prefs.contains("model.clearCLIError()"),
                      "PreferencesSheet must clear stale cliError on appear")
        XCTAssertTrue(prefs.contains("subtitleColor:"),
                      "PreferencesSheet custom color contrast warning must use amber warning color")

        let dialogs = try source("CCHouseKit/UI/Dialogs.swift")
        XCTAssertTrue(dialogs.contains("Button(action.rawValue, role: .destructive)"),
                      ".activeTerminal force-stop confirmation button must carry role: .destructive")

        XCTAssertEqual(
            QuotaBar.accessibilityLabel(name: "5 小时额度", pct: 28, reset: nil),
            "5 小时额度，已用 28%"
        )
        XCTAssertEqual(
            QuotaBar.accessibilityLabel(name: "7 天额度", pct: nil, reset: nil),
            "7 天额度，暂无数据"
        )
    }

    // MARK: 7. Theme dynamic tokens, dead tokens, browser icon, onboarding arrows, empty sidebar, rename select-all & micro-copy (M-74, M-75)

    func testThemeDynamicTokensDeadTokensAndFinalPolish() throws {
        func srgb(_ color: Color, dark: Bool) -> (CGFloat, CGFloat, CGFloat) {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            var out: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
            appearance.performAsCurrentDrawingAppearance {
                let c = NSColor(color).usingColorSpace(.sRGB)!
                out = (c.redComponent, c.greenComponent, c.blueComponent)
            }
            return out
        }
        let warnLight = srgb(Palette.warn, dark: false)
        let warnDark = srgb(Palette.warn, dark: true)
        XCTAssertNotEqual(warnLight.0, warnDark.0, accuracy: 0.01, "Palette.warn must be dynamic across Light/Dark")
        let amberLight = srgb(Palette.amberButton, dark: false)
        let amberDark = srgb(Palette.amberButton, dark: true)
        XCTAssertNotEqual(amberLight.0, amberDark.0, accuracy: 0.01, "Palette.amberButton must be dynamic across Light/Dark")

        let theme = try source("CCHouseKit/UI/Theme.swift")
        for dead in ["amberDot", "natStrong", "redNS", "greenNS", "grayNS", "amberNS"] {
            XCTAssertFalse(theme.contains("static let \(dead)"), "Dead token \(dead) should be removed from Theme.swift")
        }

        let tabs = try source("CCHouseKit/UI/Tabs.swift")
        XCTAssertTrue(tabs.contains("Image(systemName: \"globe\")"), "Stopped BrowserView should use globe icon")

        XCTAssertEqual(OnboardingSpec.Slide.isolation.stepping(by: 1), .network)
        XCTAssertEqual(OnboardingSpec.Slide.network.stepping(by: -1), .isolation)
        XCTAssertEqual(OnboardingSpec.Slide.isolation.stepping(by: -1), .isolation)
        XCTAssertEqual(OnboardingSpec.Slide.start.stepping(by: 1), .start)

        let rootView = try source("CCHouseKit/UI/RootView.swift")
        let sidebar = try XCTUnwrap(rootView.components(separatedBy: "struct SidebarView: View").dropFirst().first)
        XCTAssertTrue(sidebar.contains("if let rt = model.selected {\n                WorkspaceSidebar(rt: rt)"),
                      "Without an environment the sidebar must not expose workspace controls")

        let rename = try source("CCHouseKit/UI/RenameAccountSheet.swift")
        XCTAssertTrue(rename.contains("selectAllOnAppear: true"),
                      "RenameAccountSheet must auto-focus and select all existing text on appear")

        // Relative time & NodeURI vmess:// polish.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let twoHours = String(Int(now.timeIntervalSince1970) + 7200)
        XCTAssertEqual(Fmt.resetLabel(twoHours, now: now), "2 小时后重置")
        XCTAssertEqual(Fmt.relative(now.addingTimeInterval(30), now: now), "刚刚")
        XCTAssertTrue(NodeParseError.subscriptionOrWebpage.description.contains("vmess://"))
    }
}

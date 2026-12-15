import AppKit
import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class Issue413DesignA11yHIGTests: XCTestCase {
    // MARK: - M-16: Light & Dark ink hierarchy + placeholder color

    func testPaletteInkHierarchyStrictlyMonotonicInLightAndDark() throws {
        let appearances: [(String, NSAppearance.Name, Color)] = [
            ("Light/card", .aqua, Palette.cardSurface),
            ("Light/canvas", .aqua, Palette.canvas),
            ("Dark/card", .darkAqua, Palette.cardSurface),
            ("Dark/canvas", .darkAqua, Palette.canvas),
        ]
        for (label, name, surface) in appearances {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            let bg = resolveColor(surface, in: appearance)
            let crInk = contrastRatio(resolveColor(Palette.ink, in: appearance), over: bg)
            let crInk2 = contrastRatio(resolveColor(Palette.ink2, in: appearance), over: bg)
            let crInk3 = contrastRatio(resolveColor(Palette.ink3, in: appearance), over: bg)
            XCTAssertGreaterThan(crInk, crInk2, "\(label): ink (\(crInk)) must exceed ink2 (\(crInk2))")
            XCTAssertGreaterThan(crInk2, crInk3, "\(label): ink2 (\(crInk2)) must exceed ink3 (\(crInk3))")
            XCTAssertGreaterThanOrEqual(crInk3, name == .aqua ? 2.5 : 4.0,
                                        "\(label): ink3 (\(crInk3)) must remain legible")
        }
    }

    func testPlaceholdersUseDedicatedPlaceholderColor() throws {
        let chrome = try source("UI/SheetChrome.swift")
        let tabs = try source("UI/Tabs.swift")
        XCTAssertFalse(chrome.contains("Text(placeholder).foregroundStyle(Palette.ink3)"),
                       "CCTextField prompt must not use Palette.ink3")
        XCTAssertTrue(chrome.contains("Text(placeholder).foregroundStyle(Palette.placeholder)"),
                      "CCTextField prompt must use Palette.placeholder")
        XCTAssertFalse(tabs.contains("Text(\"输入后回车\").foregroundStyle(Palette.ink3)"),
                       "IMEBar prompt must not use Palette.ink3")
        XCTAssertTrue(tabs.contains("Text(\"输入后回车\").foregroundStyle(Palette.placeholder)"),
                      "IMEBar prompt must use Palette.placeholder")
    }

    func testFailureDetailAndSettingsRowSubtitleUseInk2() throws {
        let setup = try source("UI/BaseSetupView.swift")
        let failureNote = try XCTUnwrap(setup.components(separatedBy: "struct FailureNote: View").last)
        XCTAssertFalse(failureNote.contains("Text(detail).font(.cc(.caption, design: .monospaced)).foregroundStyle(Palette.ink3)"),
                       "FailureNote error detail must not use Palette.ink3")
        XCTAssertTrue(failureNote.contains("Text(detail).font(.cc(.caption, design: .monospaced)).foregroundStyle(Palette.ink2)"),
                      "FailureNote error detail must use Palette.ink2")

        let chrome = try source("UI/SheetChrome.swift")
        let settingsRow = try XCTUnwrap(chrome.components(separatedBy: "struct CCSettingsRow<Trailing: View>: View").last?
            .components(separatedBy: "struct CCFormField").first)
        XCTAssertFalse(settingsRow.contains("var subtitleColor: Color = Palette.ink3"),
                       "CCSettingsRow default subtitleColor must not use Palette.ink3")
        XCTAssertTrue(settingsRow.contains("var subtitleColor: Color = Palette.ink2"),
                      "CCSettingsRow default subtitleColor must use Palette.ink2")
    }

    // MARK: - M-48: Disabled primary/secondary button contrast & light OFF switch outline

    func testDisabledButtonChromeUsesNeutralSurfaceInsteadOfWholeButtonOpacity() throws {
        let theme = try source("UI/Theme.swift")
        let buttonSection = try XCTUnwrap(theme.components(separatedBy: "private struct CCButtonBody: View").last?
            .components(separatedBy: "private struct CCButtonLabelStyle").first)
        XCTAssertFalse(buttonSection.contains(".opacity(isEnabled ? 1.0 : 0.42)"),
                       "CCButtonBody must not apply 0.42 opacity to white-on-accent primary buttons")
        XCTAssertTrue(buttonSection.contains("Palette.controlDisabledBg"),
                      "Disabled buttons must use neutral Palette.controlDisabledBg")
        XCTAssertTrue(buttonSection.contains("Palette.controlDisabledInk"),
                      "Disabled buttons must use explicit Palette.controlDisabledInk")

        for (label, name) in [("Light", NSAppearance.Name.aqua), ("Dark", NSAppearance.Name.darkAqua)] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            let card = resolveColor(Palette.cardSurface, in: appearance)
            let disabledBg = composite(resolveColor(Palette.controlDisabledBg, in: appearance), over: card)
            let disabledInk = resolveColor(Palette.controlDisabledInk, in: appearance)
            let cr = contrastRatio(disabledInk, over: disabledBg)
            XCTAssertGreaterThanOrEqual(cr, 4.5, "\(label): disabled button contrast (\(cr)) must meet WCAG AA >= 4.5:1")
        }
    }

    func testPlaceholderColorIsSofterThanTertiaryInkInLightAndDark() throws {
        for (label, name) in [("Light", NSAppearance.Name.aqua), ("Dark", NSAppearance.Name.darkAqua)] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            let card = resolveColor(Palette.cardSurface, in: appearance)
            let crInk3 = contrastRatio(resolveColor(Palette.ink3, in: appearance), over: card)
            let crPlaceholder = contrastRatio(resolveColor(Palette.placeholder, in: appearance), over: card)
            XCTAssertGreaterThan(crInk3, crPlaceholder,
                                 "\(label): placeholder (\(crPlaceholder)) must be softer than ink3 (\(crInk3))")
            XCTAssertGreaterThanOrEqual(crPlaceholder, 2.4,
                                        "\(label): placeholder (\(crPlaceholder)) must remain readable")
        }
    }

    // MARK: - M-18: SidebarRow single AXButton & OnboardingGuide decorative icons

    func testSidebarRowCollapsesAccessibilityChildrenAndOnboardingHidesDecorativeIcons() throws {
        let root = try source("UI/RootView.swift")
        let row = try XCTUnwrap(root.components(separatedBy: "struct SidebarRow: View").last?
            .components(separatedBy: "extension AccountRuntime").first)
        let ignoreRange = row.range(of: ".accessibilityElement(children: .ignore)")
        let labelRange = row.range(of: ".accessibilityLabel(")
        XCTAssertNotNil(ignoreRange, "SidebarRow must collapse children into one accessibility element")
        if let ignoreRange, let labelRange {
            XCTAssertLessThan(ignoreRange.lowerBound, labelRange.lowerBound,
                              ".accessibilityElement(children: .ignore) must precede .accessibilityLabel")
        }

        let guide = try source("UI/OnboardingGuide.swift")
        let iconBlock = try XCTUnwrap(guide.components(separatedBy: "Image(systemName: bullet.icon)").last?
            .components(separatedBy: "Text(bullet.title)").first)
        XCTAssertTrue(iconBlock.contains(".accessibilityHidden(true)"),
                      "OnboardingGuide decorative bullet icons must be hidden from VoiceOver")
    }

    // MARK: - M-47: Standard macOS menu items, status-bar openAccount guard, setTab error toast

    func testMainMenuIncludesStandardMacOSWindowViewAndAppItems() throws {
        _ = NSApplication.shared
        try withModel { model in
            let delegate = AppDelegate(model: model) { _ in }
            let main = delegate.buildMainMenu()

            let appMenu = try XCTUnwrap(main.items.first(where: { $0.submenu?.title == "cchouse" })?.submenu)
            let hideOthers = try XCTUnwrap(appMenu.item(withTitle: "隐藏其他"))
            XCTAssertEqual(hideOthers.action, #selector(NSApplication.hideOtherApplications(_:)))
            XCTAssertEqual(hideOthers.keyEquivalent, "h")
            XCTAssertEqual(hideOthers.keyEquivalentModifierMask, [.command, .option])
            let showAll = try XCTUnwrap(appMenu.item(withTitle: "全部显示"))
            XCTAssertEqual(showAll.action, #selector(NSApplication.unhideAllApplications(_:)))

            let viewMenu = try XCTUnwrap(main.items.first(where: { $0.submenu?.title == "视图" })?.submenu)
            let toggleSidebar = try XCTUnwrap(viewMenu.item(withTitle: "显示/隐藏侧边栏"))
            XCTAssertEqual(toggleSidebar.action, #selector(NSSplitViewController.toggleSidebar(_:)))
            XCTAssertEqual(toggleSidebar.keyEquivalent, "s")
            XCTAssertEqual(toggleSidebar.keyEquivalentModifierMask, [.command, .control])
            let fullScreen = try XCTUnwrap(viewMenu.item(withTitle: "进入全屏"))
            XCTAssertEqual(fullScreen.action, #selector(NSWindow.toggleFullScreen(_:)))
            XCTAssertEqual(fullScreen.keyEquivalent, "f")
            XCTAssertEqual(fullScreen.keyEquivalentModifierMask, [.command, .control])

            // Updating the workspace menu must preserve standard View commands.
            delegate.updateWorkspaceMenu()
            XCTAssertNotNil(viewMenu.item(withTitle: "显示/隐藏侧边栏"))
            XCTAssertNotNil(viewMenu.item(withTitle: "进入全屏"))

            let windowMenu = try XCTUnwrap(main.items.first(where: { $0.submenu?.title == "窗口" })?.submenu)
            let closeWin = try XCTUnwrap(windowMenu.item(withTitle: "关闭窗口"))
            XCTAssertEqual(closeWin.action, #selector(NSWindow.performClose(_:)))
            XCTAssertEqual(closeWin.keyEquivalent, "w")
            let zoomWin = try XCTUnwrap(windowMenu.item(withTitle: "缩放"))
            XCTAssertEqual(zoomWin.action, #selector(NSWindow.performZoom(_:)))
            XCTAssertNotNil(windowMenu.item(withTitle: "最小化"))
            XCTAssertNotNil(windowMenu.item(withTitle: "cchouse 主窗口"))
        }
    }

    // MARK: - M-46: CCH_BACKGROUND=1 non-modal exit on data root refusal

    func testBackgroundDataRootRefusalExitsWithoutModalAndPreservesFiles() throws {
        let root = URL(fileURLWithPath: "/tmp/cch413-bg-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("layout-version")
        let sentinel = root.appendingPathComponent("sentinel")
        try Data("2\n".utf8).write(to: marker)
        try Data("preserve\n".utf8).write(to: sentinel)

        let bgEnv = ["CCH_BACKGROUND": "1", "CCHOUSE_HOME": root.path]
        XCTAssertFalse(AppDelegate.shouldPresentDataRootRefusalModal(environment: bgEnv))
        XCTAssertTrue(AppDelegate.shouldPresentDataRootRefusalModal(environment: [:]))
        XCTAssertTrue(AppDelegate.shouldPresentDataRootRefusalModal(environment: ["CCH_BACKGROUND": "1"]))

        let delegate = AppDelegate()
        var modalPresented = false
        var exitCode: Int32?
        let archived = delegate.handleDataRootRefusal(
            CCHPaths(root: root),
            DataLayout.Refusal.unsupportedVersion(root: root.path, version: "2"),
            allowArchive: true,
            environment: bgEnv,
            presentAlert: { _ in
                modalPresented = true
                return .alertFirstButtonReturn
            },
            terminate: { code in exitCode = code }
        )
        XCTAssertNil(archived)
        XCTAssertFalse(modalPresented, "CCH_BACKGROUND=1 must never present runModal() on data root refusal")
        XCTAssertEqual(exitCode, 1, "CCH_BACKGROUND=1 data root refusal must terminate with non-zero exit code")
        XCTAssertEqual(try Data(contentsOf: marker), Data("2\n".utf8))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("preserve\n".utf8))
    }

    func testStatusBarOpenAccountRespectsActiveSheetAndDialog() throws {
        _ = NSApplication.shared
        try withModel { model in
            let first = try addAccount("cc01", to: model)
            let second = try addAccount("cc02", to: model)
            model.selectedID = first.id
            model.tab = .overview

            let delegate = AppDelegate(model: model) { _ in }
            let status = NSMenu()
            delegate.menuNeedsUpdate(status)
            let secondItem = try XCTUnwrap(status.items.first { ($0.representedObject as? String) == second.id.rawValue })

            model.sheet = .preferences
            status.update()
            XCTAssertFalse(secondItem.isEnabled, "status-bar account switch must be disabled while a sheet is open")
            _ = delegate.perform(try XCTUnwrap(secondItem.action), with: secondItem)
            XCTAssertEqual(model.selectedID, first.id, "openAccount must not switch accounts behind an active sheet")
            XCTAssertEqual(model.tab, .overview)

            model.sheet = nil
            model.dialog = .error("示例错误")
            status.update()
            XCTAssertFalse(secondItem.isEnabled, "status-bar account switch must be disabled while a dialog is open")
            _ = delegate.perform(try XCTUnwrap(secondItem.action), with: secondItem)
            XCTAssertEqual(model.selectedID, first.id, "openAccount must not switch accounts behind an active dialog")
            XCTAssertEqual(model.tab, .overview)

            model.dialog = nil
            status.update()
            XCTAssertTrue(secondItem.isEnabled, "status-bar account switch re-enables once modals dismiss")
        }
    }

    func testSetTabSurfacesSynchronousStartFailureToast() throws {
        try withModel { model in
            let account = try addAccount("cc01", to: model)
            model.selectedID = account.id
            model.tab = .overview
            account.preparationBlocksStart = { true }

            model.setTab(.browser)

            XCTAssertNotNil(model.toast, "setTab(.browser) must surface synchronous rt.start() failure via toast")
            XCTAssertEqual(model.toast?.message, "正在准备，请稍候")
        }
    }

    // MARK: - M-57: 0-account Welcome & Setup trailing utility toolbar menu

    func testWelcomeAndSetupPagesExposeTrailingUtilityMenu() throws {
        let root = try source("UI/RootView.swift")
        let detail = try XCTUnwrap(root.components(separatedBy: "private var detailContent: some View").last?
            .components(separatedBy: "struct SidebarView: View").first)
        XCTAssertTrue(detail.contains(".toolbar"), "WelcomeView and BaseSetupView pages must expose a toolbar menu")
        XCTAssertTrue(root.contains("struct EmptyStateMoreMenu: View"), "Empty-state toolbar must provide a trailing utility menu")
        let menu = try XCTUnwrap(root.components(separatedBy: "struct EmptyStateMoreMenu: View").last)
        for required in ["偏好设置…", "ExtensionsEntrySpec.title", "使用说明", "导出诊断包…", "model.canPresentGlobalSheet"] {
            XCTAssertTrue(menu.contains(required), "EmptyStateMoreMenu missing \(required)")
        }
    }

    // MARK: - Helpers

    private func source(_ relative: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/\(relative)").standardizedFileURL
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func resolveColor(_ color: Color, in appearance: NSAppearance) -> (r: Double, g: Double, b: Double, a: Double) {
        var result: (Double, Double, Double, Double) = (0, 0, 0, 1)
        appearance.performAsCurrentDrawingAppearance {
            let srgb = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
            result = (Double(srgb.redComponent), Double(srgb.greenComponent),
                      Double(srgb.blueComponent), Double(srgb.alphaComponent))
        }
        return result
    }

    private func composite(_ fg: (r: Double, g: Double, b: Double, a: Double),
                           over bg: (r: Double, g: Double, b: Double, a: Double)) -> (r: Double, g: Double, b: Double, a: Double) {
        (fg.r * fg.a + bg.r * (1 - fg.a),
         fg.g * fg.a + bg.g * (1 - fg.a),
         fg.b * fg.a + bg.b * (1 - fg.a),
         1.0)
    }

    private func contrastRatio(_ fg: (r: Double, g: Double, b: Double, a: Double),
                               over bg: (r: Double, g: Double, b: Double, a: Double)) -> Double {
        let r = fg.r * fg.a + bg.r * (1 - fg.a)
        let g = fg.g * fg.a + bg.g * (1 - fg.a)
        let b = fg.b * fg.a + bg.b * (1 - fg.a)
        func linear(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let l1 = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        let l2 = 0.2126 * linear(bg.r) + 0.7152 * linear(bg.g) + 0.0722 * linear(bg.b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func withModel(_ test: (AppModel) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/tmp/cch413-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try AppModel(paths: CCHPaths(root: root), secrets: nil)
        defer { model.shutdownControl() }
        try test(model)
    }

    private func addAccount(_ rawID: String, to model: AppModel) throws -> AccountRuntime {
        let id = try XCTUnwrap(AccountID(rawID))
        try FileManager.default.createDirectory(at: model.store.paths.accountDir(id), withIntermediateDirectories: true)
        let config = try model.store.save(AccountConfig(id: id, displayName: rawID, macAddress: "02:11:22:33:44:55",
                                                       cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                                       createdAt: Date(), machineIdB64: "AAAA"))
        return model.added(config)
    }
}

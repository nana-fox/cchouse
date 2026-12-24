import CCHCore
import Foundation
import XCTest

/// 外观明暗与终端配色 (#288): persisted choices, palettes, and the guest op.
final class AppearanceTests: XCTestCase {
    private func decodeState(_ json: String) throws -> GlobalState {
        try JSONDecoder().decode(GlobalState.self, from: Data(json.utf8))
    }

    func testOldStateFilesDecodeWithDefaults() throws {
        for json in ["{}", #"{"default_tier":"standard","clipboard_sync":false,"selected_account":"work"}"#] {
            let s = try decodeState(json)
            XCTAssertEqual(s.appearance, .system)
            XCTAssertEqual(s.terminalTheme, .followAppearance)
            XCTAssertNil(s.terminalCustomColors)
            XCTAssertNil(s.hiddenSidebarItems)
            XCTAssertTrue(s.clipboardSync)
        }
        XCTAssertEqual(try decodeState(#"{"selected_account":"work","clipboard_sync":false}"#).selectedAccount?.rawValue, "work")
    }

    func testUnknownOrBrokenValuesFallBackInsteadOfFailing() throws {
        let s = try decodeState(##"{"appearance":"sepia","terminal_theme":"neon","terminal_custom_colors":{"background":"#12","foreground":7},"hidden_sidebar_items":[1],"selected_account":"work","clipboard_sync":false}"##)
        XCTAssertEqual(s.appearance, .system)
        XCTAssertEqual(s.terminalTheme, .followAppearance)
        XCTAssertNil(s.terminalCustomColors)
        XCTAssertNil(s.hiddenSidebarItems)
        XCTAssertEqual(s.selectedAccount?.rawValue, "work")
        XCTAssertTrue(s.clipboardSync)
    }

    func testChoicesRoundTripAsHex() throws {
        var s = GlobalState()
        s.appearance = .dark
        s.terminalTheme = .custom
        s.terminalCustomColors = TerminalCustomColors(background: RGB(0x102030), foreground: RGB(0xF0E0D0))
        let data = try JSONEncoder().encode(s)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["appearance"] as? String, "dark")
        XCTAssertEqual(obj["terminal_theme"] as? String, "custom")
        XCTAssertEqual(obj["terminal_custom_colors"] as? [String: String], ["background": "#102030", "foreground": "#F0E0D0"])
        let back = try JSONDecoder().decode(GlobalState.self, from: data)
        XCTAssertEqual(back.appearance, .dark)
        XCTAssertEqual(back.terminalTheme, .custom)
        XCTAssertEqual(back.terminalCustomColors, s.terminalCustomColors)
    }

    func testHexParsing() {
        XCTAssertEqual(RGB(hex: "#13161D"), RGB(0x13161D))
        XCTAssertEqual(RGB(hex: "13161d"), RGB(0x13161D))
        XCTAssertEqual(RGB(0x0A0B0C).hex, "#0A0B0C")
        for bad in ["", "#", "#1234", "#1234567", "zzzzzz", "#12 456", "+12345"] {
            XCTAssertNil(RGB(hex: bad), bad)
        }
    }

    func testFollowAppearanceSwitchesBetweenPaperAndCharcoal() {
        let light = TerminalPalette.resolve(.followAppearance, custom: nil, appearanceIsDark: false)
        let dark = TerminalPalette.resolve(.followAppearance, custom: nil, appearanceIsDark: true)
        XCTAssertEqual(light, .light)
        XCTAssertEqual(dark, .dark)
        XCTAssertFalse(light.isDark)
        XCTAssertNotEqual(light.background, RGB(0xFFFFFF), "soft paper, not pure white")
        XCTAssertTrue(dark.isDark)
        XCTAssertEqual(dark.background, RGB(0x13161D), "the charcoal canvas stays as it was")
        XCTAssertEqual(TerminalPalette.resolve(.alwaysDark, custom: nil, appearanceIsDark: false), .dark)
        XCTAssertEqual(dark.secondaryInk, dark.foreground.mixed(with: dark.background, 0.38), "high-contrast themes keep the usual fade")
    }

    func testEveryThemeHasSixteenReadableColors() {
        for theme in TerminalThemeID.allCases {
            for isDark in [false, true] {
                let p = TerminalPalette.resolve(theme, custom: nil, appearanceIsDark: isDark)
                XCTAssertEqual(p.ansi.count, 16, "\(theme)")
                XCTAssertGreaterThanOrEqual(p.foreground.contrast(with: p.background), 4.5, "\(theme) text")
                XCTAssertGreaterThanOrEqual(p.cursor.contrast(with: p.background), 3, "\(theme) caret")
                XCTAssertGreaterThanOrEqual(p.secondaryInk.contrast(with: p.toolbar), 3, "\(theme) secondary ink")
            }
        }
    }

    func testDefaultPalettesKeepEveryColoredAnsiReadable() {
        // Red…cyan, normal and bright: what `ls`, git and Claude Code's diff colors use.
        for p in [TerminalPalette.light, .dark] {
            for i in Array(1...6) + Array(9...14) {
                XCTAssertGreaterThanOrEqual(p.ansi[i].contrast(with: p.background), 4.5, "\(p.isDark ? "dark" : "light") ANSI \(i)")
            }
        }
    }

    func testWhiteAndBrightWhiteStayReadableOnLightCanvases() {
        // `printf '\e[97m'` and bold white are ordinary text; on paper they must not fade into it.
        for theme in TerminalThemeID.allCases {
            let p = TerminalPalette.resolve(theme, custom: nil, appearanceIsDark: false)
            guard !p.isDark else { continue }
            for i in [7, 15] {
                XCTAssertGreaterThanOrEqual(p.ansi[i].contrast(with: p.background), 4.5, "\(theme) ANSI \(i)")
            }
        }
    }

    func testCustomColorsPickAnsiByBackgroundBrightness() {
        let paper = TerminalPalette.custom(TerminalCustomColors(background: RGB(0xFFF8E7), foreground: RGB(0x222222)))
        XCTAssertEqual(paper.ansi, TerminalPalette.light.ansi)
        XCTAssertEqual(paper.background, RGB(0xFFF8E7))
        XCTAssertEqual(paper.foreground, RGB(0x222222))
        XCTAssertEqual(paper.cursor, RGB(0x222222))
        XCTAssertFalse(paper.isDark)
        let night = TerminalPalette.custom(TerminalCustomColors(background: RGB(0x000000), foreground: RGB(0x00FF00)))
        XCTAssertEqual(night.ansi, TerminalPalette.dark.ansi)
        XCTAssertTrue(night.isDark)
        XCTAssertNotEqual(night.selection, night.background)
        XCTAssertEqual(TerminalPalette.resolve(.custom, custom: nil, appearanceIsDark: false),
                       TerminalPalette.custom(.initial), "自定义 without saved colors starts from the dark terminal")
    }

    func testColorSchemeOp() throws {
        for (scheme, raw) in [(GuestColorScheme.light, "light"), (.dark, "dark")] {
            let line = try GuestProtocol.Request.colorScheme(scheme).line(id: "7")
            XCTAssertEqual(line.last, UInt8(ascii: "\n"))
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])
            XCTAssertEqual(obj as NSDictionary, ["id": "7", "op": "color_scheme", "scheme": raw])
            XCTAssertNil(GuestProtocol.Request.colorScheme(scheme).validate())
        }
        XCTAssertEqual(GuestColorScheme(isDark: true), .dark)
        XCTAssertEqual(GuestColorScheme(isDark: false), .light)
    }
}

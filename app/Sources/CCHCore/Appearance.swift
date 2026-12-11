import Foundation

/// 偏好设置「外观」: the App's light / dark override (`NSApp.appearance`).
public enum AppearanceMode: String, Codable, Sendable, CaseIterable {
    case system, light, dark

    public var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// What the guest desktop (GTK / Chromium) is told to use. `color_scheme` on vsock 1024.
public enum GuestColorScheme: String, Codable, Sendable {
    case light, dark

    public init(isDark: Bool) { self = isDark ? .dark : .light }
}

/// An sRGB color stored as `#RRGGBB`.
public struct RGB: Equatable, Hashable, Sendable {
    public var red: UInt8, green: UInt8, blue: UInt8

    public init(_ hex: UInt32) {
        red = UInt8((hex >> 16) & 0xFF); green = UInt8((hex >> 8) & 0xFF); blue = UInt8(hex & 0xFF)
    }

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red; self.green = green; self.blue = blue
    }

    /// `#RRGGBB` or `RRGGBB`, case-insensitive. Anything else is nil.
    public init?(hex: String) {
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : Substring(hex)
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit), let value = UInt32(digits, radix: 16) else { return nil }
        self.init(value)
    }

    public var hex: String { String(format: "#%02X%02X%02X", red, green, blue) }

    /// WCAG relative luminance, 0 (black) … 1 (white).
    public var luminance: Double {
        func linear(_ c: UInt8) -> Double {
            let v = Double(c) / 255
            return v <= 0.039_28 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    public var isDark: Bool { luminance < 0.18 }

    /// WCAG contrast ratio between two colors (1 … 21).
    public func contrast(with other: RGB) -> Double {
        let (a, b) = (luminance, other.luminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// `fraction` of the way from `self` to `other`.
    public func mixed(with other: RGB, _ fraction: Double) -> RGB {
        func mix(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8((Double(a) + (Double(b) - Double(a)) * fraction).rounded()) }
        return RGB(red: mix(red, other.red), green: mix(green, other.green), blue: mix(blue, other.blue))
    }
}

extension RGB: Codable {
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let color = RGB(hex: text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "expected #RRGGBB"))
        }
        self = color
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(hex)
    }
}

/// 偏好设置「终端配色」.
public enum TerminalThemeID: String, Codable, Sendable, CaseIterable {
    case followAppearance = "follow"
    case alwaysDark = "dark"
    case tokyoNight = "tokyo-night"
    case catppuccinMocha = "catppuccin-mocha"
    case solarizedDark = "solarized-dark"
    case solarizedLight = "solarized-light"
    case custom

    public var label: String {
        switch self {
        case .followAppearance: return "跟随外观"
        case .alwaysDark: return "始终深色"
        case .tokyoNight: return "Tokyo Night"
        case .catppuccinMocha: return "Catppuccin Mocha"
        case .solarizedDark: return "Solarized Dark"
        case .solarizedLight: return "Solarized Light"
        case .custom: return "自定义"
        }
    }
}

/// 自定义 terminal colors. The other colors follow from the background's brightness.
public struct TerminalCustomColors: Codable, Equatable, Sendable {
    public var background: RGB
    public var foreground: RGB

    public init(background: RGB, foreground: RGB) {
        self.background = background; self.foreground = foreground
    }

    /// What 自定义 starts from: the current dark terminal.
    public static let initial = TerminalCustomColors(background: TerminalPalette.dark.background,
                                                     foreground: TerminalPalette.dark.foreground)
}

/// Everything the built-in terminal draws with: canvas, text, caret, selection and the 16 ANSI colors.
public struct TerminalPalette: Equatable, Sendable {
    public var background: RGB
    public var foreground: RGB
    public var cursor: RGB
    public var selection: RGB
    /// ANSI 0–7 then bright 8–15.
    public var ansi: [RGB]

    public init(background: RGB, foreground: RGB, cursor: RGB, selection: RGB, ansi: [RGB]) {
        precondition(ansi.count == 16, "a terminal palette has 16 ANSI colors")
        self.background = background; self.foreground = foreground
        self.cursor = cursor; self.selection = selection; self.ansi = ansi
    }

    private init(_ background: UInt32, _ foreground: UInt32, cursor: UInt32, selection: UInt32, ansi: [UInt32]) {
        self.init(background: RGB(background), foreground: RGB(foreground), cursor: RGB(cursor),
                  selection: RGB(selection), ansi: ansi.map(RGB.init))
    }

    public var isDark: Bool { background.isDark }

    /// The terminal's toolbar: one small step from the canvas toward the text.
    public var toolbar: RGB { background.mixed(with: foreground, isDark ? 0.04 : 0.035) }
    /// Secondary text on the canvas and toolbar (directory detail, 外部会话): text faded toward the canvas,
    /// less so on low-contrast themes (Solarized), so it never drops below 3:1 on the toolbar.
    public var secondaryInk: RGB {
        var fade = 0.38
        while fade > 0, foreground.mixed(with: background, fade).contrast(with: toolbar) < 3 { fade -= 0.02 }
        return foreground.mixed(with: background, max(fade, 0))
    }

    /// 跟随外观 in dark mode and 始终深色: the charcoal canvas the terminal has always used.
    public static let dark = TerminalPalette(
        0x13161D, 0xE5E7EB, cursor: 0xE5E7EB, selection: 0x2F3B52,
        ansi: [0x484F58, 0xFF7B72, 0x3FB950, 0xD29922, 0x58A6FF, 0xBC8CFF, 0x39C5CF, 0xB1BAC4,
               0x6E7681, 0xFFA198, 0x56D364, 0xE3B341, 0x79C0FF, 0xD2A8FF, 0x56D4DD, 0xF0F3F6])

    /// 跟随外观 in light mode: soft paper white with dark, high-contrast ANSI colors. White and bright
    /// white are greys dark enough to read on the paper, as programs print them as text.
    public static let light = TerminalPalette(
        0xFAFAF8, 0x1F2328, cursor: 0x1F2328, selection: 0xCFE3FB,
        ansi: [0x24292F, 0xCF222E, 0x116329, 0x7D4E00, 0x0969DA, 0x8250DF, 0x1B7C83, 0x636C76,
               0x57606A, 0xA40E26, 0x1A7F37, 0x633C01, 0x0550AE, 0x6639BA, 0x136061, 0x4F5760])

    public static let tokyoNight = TerminalPalette(
        0x1A1B26, 0xC0CAF5, cursor: 0xC0CAF5, selection: 0x33467C,
        ansi: [0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
               0x414868, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5])

    public static let catppuccinMocha = TerminalPalette(
        0x1E1E2E, 0xCDD6F4, cursor: 0xF5E0DC, selection: 0x45475A,
        ansi: [0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xBAC2DE,
               0x585B70, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xA6ADC8])

    public static let solarizedDark = TerminalPalette(
        0x002B36, 0x839496, cursor: 0x93A1A1, selection: 0x073642,
        ansi: [0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
               0x335E69, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3])

    /// Text is base01 rather than base00: base00 on base3 is only 4.1:1. White and bright white are
    /// base01 and base02, since base2 / base3 would vanish into the canvas.
    public static let solarizedLight = TerminalPalette(
        0xFDF6E3, 0x586E75, cursor: 0x073642, selection: 0xEEE8D5,
        ansi: [0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0x586E75,
               0x002B36, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0x073642])

    /// 自定义: the user's canvas and text; caret, selection and ANSI follow the canvas brightness.
    public static func custom(_ colors: TerminalCustomColors) -> TerminalPalette {
        let base = colors.background.isDark ? dark : light
        return TerminalPalette(background: colors.background, foreground: colors.foreground, cursor: colors.foreground,
                               selection: colors.background.mixed(with: colors.foreground, 0.25), ansi: base.ansi)
    }

    /// The palette for a theme choice while the App is in light or dark appearance.
    public static func resolve(_ theme: TerminalThemeID, custom: TerminalCustomColors?, appearanceIsDark: Bool) -> TerminalPalette {
        switch theme {
        case .followAppearance: return appearanceIsDark ? dark : light
        case .alwaysDark: return dark
        case .tokyoNight: return tokyoNight
        case .catppuccinMocha: return catppuccinMocha
        case .solarizedDark: return solarizedDark
        case .solarizedLight: return solarizedLight
        case .custom: return Self.custom(custom ?? .initial)
        }
    }
}

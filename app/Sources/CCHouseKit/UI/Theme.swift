import AppKit
import CCHCore
import SwiftUI
import UniformTypeIdentifiers

struct CCType {
    enum Numeral: CGFloat {
        case s = 16
        case m = 22
        case l = 26
        case xl = 30
    }

    let size: CGFloat

    private init(size: CGFloat) { self.size = size }

    static let micro = Self(size: 10)
    static let caption = Self(size: 11.5)
    static let footnote = Self(size: 12)
    static let body = Self(size: 13)
    static let emphasis = Self(size: 13.5)
    static let title = Self(size: 16)
    static let display = Self(size: 18)

    static func numeral(_ size: Numeral) -> Self { Self(size: size.rawValue) }
}

enum CCIcon: CGFloat {
    case inline = 10.5
    case control = 11.5
    case status = 15
    case hero = 32
}

extension Font {
    static func cc(_ type: CCType, weight: Weight = .regular, design: Design = .default) -> Font {
        .system(size: type.size, weight: weight, design: design)
    }

    static func cc(_ icon: CCIcon, weight: Weight = .regular) -> Font {
        .system(size: icon.rawValue, weight: weight)
    }
}

enum Radius {
    static let inline: CGFloat = 6
    static let control: CGFloat = 8
    static let field: CGFloat = 10
    static let card: CGFloat = 14
}

/// Adaptive macOS design tokens (Light / Dark).
enum Palette {
    static let ink = Color(nsColor: .labelColor)
    static let ink2 = Color(nsColor: .secondaryLabelColor)
    static let ink3 = Color.dynamic(light: 0x8A94A3, dark: 0x858E9E)
    /// Dedicated placeholder ink (strictly softer than `ink3` in both appearances; explicit dynamic sRGB
    /// because SwiftUI `TextField`/`SecureField` prompts ignore catalog `NSColor.placeholderTextColor`).
    static let placeholder = Color.dynamic(light: 0x949DAA, dark: 0x768092)
    static let hairline = Color.dynamic(light: 0x0F172A, lightAlpha: 0.08, dark: 0xFFFFFF, darkAlpha: 0.09)
    static let hairline2 = Color.dynamic(light: 0x0F172A, lightAlpha: 0.13, dark: 0xFFFFFF, darkAlpha: 0.15)
    static let controlOffBorder = Color.dynamic(light: 0x0F172A, lightAlpha: 0.22, dark: 0xFFFFFF, darkAlpha: 0.0)
    static let planBadge = Color.dynamic(light: 0x0F172A, lightAlpha: 0.06, dark: 0xFFFFFF, darkAlpha: 0.10)
    static let segmentedTrack = Color.dynamic(light: 0x0F172A, lightAlpha: 0.055, dark: 0xFFFFFF, darkAlpha: 0.08)
    static let accent = Color.accentColor
    static let accentHover = Color.accentColor.opacity(0.86)
    static let accentSoft = Color.accentColor.opacity(0.14)
    static let defaultPillDarkInk = Color(hex: 0xD5E9FF)
    static let defaultPillDarkSurface = Color(hex: 0x244568)
    static let green = Color(nsColor: .systemGreen)
    static let greenText = Color.dynamic(light: 0x15803D, dark: 0x4ADE80)
    static let red = Color(nsColor: .systemRed)
    static let amber = Color.dynamic(light: 0xB45309, dark: 0xFBBF24)
    static let hostConnectTerminalInk = Color(hex: 0xFFD49A)
    static let hostConnectTerminalSurface = Color(hex: 0x53341E)
    static let amberSoft = Color.dynamic(light: 0xF59E0B, lightAlpha: 0.12, dark: 0xF59E0B, darkAlpha: 0.18)
    static let grayDot = Color(nsColor: .tertiaryLabelColor)
    static let canvas = Color.dynamic(light: 0xF7F7F8, dark: 0x141518)
    static let cardSurface = Color.dynamic(light: 0xFFFFFF, dark: 0x24262B)
    static let controlSurface = Color.dynamic(light: 0x0F172A, lightAlpha: 0.045, dark: 0xFFFFFF, darkAlpha: 0.07)
    static let controlDisabledBg = Color.dynamic(light: 0x0F172A, lightAlpha: 0.06, dark: 0xFFFFFF, darkAlpha: 0.08)
    static let controlDisabledInk = Color.dynamic(light: 0x646D7A, dark: 0x9CA4B2)
    static let pillSurface = Color.dynamic(light: 0xF1F5F9, dark: 0xFFFFFF, darkAlpha: 0.07)
    static let sidebar = Color(red: 236 / 255, green: 241 / 255, blue: 249 / 255).opacity(0.68)
    static let toastSurface = Color(hex: 0x18181B).opacity(0.9)
    static let displayVeil = Color(hex: 0x14161B).opacity(0.78)
    static let workspaceControlShadow = Color(hex: 0x0F172A).opacity(0.10)
    static let imeShadow = Color(hex: 0x0F1D38).opacity(0.24)

    static let warn = Color(hex: 0xF59E0B)
    /// `--amber-dot`: host_direct (本机网络) status dot.
    static let amberDot = Color(hex: 0xF59E0B)
    /// Amber warning icon / nat banner.
    static let amberButton = Color(hex: 0xD97706)
    static let dangerBg = Color.dynamic(light: 0xFEF2F2, dark: 0x3A1718)
    static let dangerBorder = Color.dynamic(light: 0xFECACA, dark: 0x7F1D1D)
    static let dangerText = Color.dynamic(light: 0x991B1B, dark: 0xFCA5A5)
    static let dangerStrong = Color.dynamic(light: 0x7F1D1D, dark: 0xFECACA)
    static let infoBg = Color.dynamic(light: 0xEFF6FF, dark: 0x172540)
    static let infoBorder = Color.dynamic(light: 0xBFDBFE, dark: 0x1E3A8A)
    static let infoText = Color.dynamic(light: 0x1E40AF, dark: 0x93C5FD)
    static let natBg = Color.dynamic(light: 0xFFFBEB, dark: 0x2F2411)
    static let natBorder = Color.dynamic(light: 0xFDE68A, dark: 0x78350F)
    static let natText = Color.dynamic(light: 0x92400E, dark: 0xFDE68A)
    static let natStrong = Color.dynamic(light: 0x78350F, dark: 0xFEF3C7)

    static let redNS = NSColor(srgbRed: 0xE5 / 255, green: 0x39 / 255, blue: 0x35 / 255, alpha: 1)
    static let greenNS = NSColor(srgbRed: 0x28 / 255, green: 0xCD / 255, blue: 0x41 / 255, alpha: 1)
    static let grayNS = NSColor(srgbRed: 0xA3 / 255, green: 0xAC / 255, blue: 0xB9 / 255, alpha: 1)
    static let amberNS = NSColor(srgbRed: 0xF5 / 255, green: 0x9E / 255, blue: 0x0B / 255, alpha: 1)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    static func dynamic(light: UInt32, lightAlpha: CGFloat = 1, dark: UInt32, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            let alpha = isDark ? darkAlpha : lightAlpha
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255,
                           alpha: alpha)
        })
    }
}

extension RGB {
    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }

    var color: Color { Color(nsColor: nsColor) }

    /// The sRGB value of `color` (a color well may hand back any color space).
    init(_ color: NSColor) {
        let c = color.usingColorSpace(.sRGB) ?? color
        func byte(_ v: CGFloat) -> UInt8 { UInt8((min(max(v, 0), 1) * 255).rounded()) }
        self.init(red: byte(c.redComponent), green: byte(c.greenComponent), blue: byte(c.blueComponent))
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

/// The terminal tab's chrome (toolbar, stopped page, directory menu), drawn from the terminal palette
/// so the canvas, toolbar and SwiftTerm view meet without a seam in every theme.
struct TerminalChrome {
    let palette: TerminalPalette

    var canvas: Color { palette.background.color }
    var toolbar: Color { palette.toolbar.color }
    var ink: Color { palette.foreground.color }
    var ink2: Color { palette.secondaryInk.color }
    /// Hover fills, hairlines and the folder capsule: white on a dark canvas, black on a light one.
    var overlay: Color { palette.isDark ? .white : .black }
    var colorScheme: ColorScheme { palette.isDark ? .dark : .light }
}

struct StatusDot: View {
    var color: Color
    var size: CGFloat = 7.5
    var halo: Bool = false
    var ring: Color? = nil

    var body: some View {
        ZStack {
            if let ring {
                Circle()
                    .stroke(ring, lineWidth: 1)
                    .frame(width: size + 2, height: size + 2)
            } else if halo {
                Circle()
                    .fill(color.opacity(0.20))
                    .frame(width: size + 5, height: size + 5)
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: halo ? size + 5 : size, height: halo ? size + 5 : size)
    }
}

extension AccountRuntime {
    var city: String {
        AccountStatusSpec.networkLabel(mode: mode, pendingBinding: NodeWizard.needsBinding(self),
                                       probe: displayedProbe)
    }
}

/// The two filled button levels (docs/ux/README.md §5): `.ccPrimary` (one per area, rightmost,
/// `.defaultAction`) and `.cc` (secondary, soft native outline). Inline actions use `.ccLink`.
struct CCButtonStyle: ButtonStyle {
    enum Kind { case normal, primary }
    var kind: Kind = .normal
    var large = false

    func makeBody(configuration: Configuration) -> some View {
        CCButtonBody(configuration: configuration, kind: kind, large: large)
    }
}

private struct CCButtonBody: View {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    let configuration: ButtonStyle.Configuration
    let kind: CCButtonStyle.Kind
    let large: Bool

    var body: some View {
        let activeHover = hovered && isEnabled
        let pressed = configuration.isPressed && isEnabled
        let bg: Color
        let fg: Color
        let shadowColor: Color
        let border: Color

        if !isEnabled {
            bg = Palette.controlDisabledBg
            fg = Palette.controlDisabledInk
            shadowColor = .clear
            border = Palette.hairline2
        } else {
            switch kind {
            case .normal:
                bg = pressed || activeHover ? Palette.controlSurface : Palette.cardSurface
                fg = Palette.ink
                shadowColor = .clear
                border = Palette.hairline2
            case .primary:
                bg = pressed ? Palette.accent.opacity(0.82) : (activeHover ? Palette.accentHover : Palette.accent)
                fg = .white
                shadowColor = Palette.accent.opacity(0.22)
                border = Color.white.opacity(0.14)
            }
        }

        let label = configuration.label
            .labelStyle(CCButtonLabelStyle())
            .font(.cc(large ? .body : .footnote, weight: .medium))
            .foregroundStyle(fg)
            .lineLimit(1)
            .frame(height: large ? 36 : 26)

        return Group {
            if #available(macOS 26.0, *) {
                label
                    .padding(.horizontal, large ? 18 : 13)
                    .background(
                        Capsule()
                            .fill(bg)
                            .shadow(color: shadowColor, radius: 1.5, x: 0, y: 0.5)
                    )
                    .hairlineBorder(Capsule(), border)
                    .contentShape(Capsule())
            } else {
                label
                    .padding(.horizontal, large ? 14 : 11)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .fill(bg)
                            .shadow(color: shadowColor, radius: 1.5, x: 0, y: 0.5)
                    )
                    .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous),
                                    isEnabled && kind == .primary ? Color.white.opacity(0.10) : border)
                    .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            }
        }
        .scaleEffect(pressed ? 0.98 : 1)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

private struct CCButtonLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.cc(.control, weight: .medium))
            configuration.title
        }
    }
}

/// Inline link (docs/ux/README.md §5): accent text or `Label(title, systemImage:)`, no border,
/// a soft tint and the pointing hand on hover. Replaces ghost / plain text buttons.
struct CCLinkButtonStyle: ButtonStyle {
    var tint: Color = Palette.accent

    func makeBody(configuration: Configuration) -> some View {
        CCLinkButtonBody(configuration: configuration, tint: tint)
    }
}

private struct CCLinkButtonBody: View {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    @State private var cursorPushed = false
    let configuration: ButtonStyle.Configuration
    let tint: Color

    var body: some View {
        let lit = hovered && isEnabled
        configuration.label
            .labelStyle(CCLinkLabelStyle())
            .font(.cc(.footnote, weight: .medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .frame(minHeight: 22)
            .background(
                RoundedRectangle(cornerRadius: Radius.inline, style: .continuous)
                    .fill(tint.opacity(configuration.isPressed && isEnabled ? 0.16 : (lit ? 0.09 : 0)))
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.42)
            .contentShape(RoundedRectangle(cornerRadius: Radius.inline, style: .continuous))
            .onHover { inside in
                hovered = inside
                setCursor(inside && isEnabled)
            }
            .onChange(of: isEnabled) { if !isEnabled { setCursor(false) } }
            .onDisappear { setCursor(false) }
            .animation(.easeOut(duration: 0.12), value: hovered)
    }

    private func setCursor(_ hand: Bool) {
        if hand, !cursorPushed { NSCursor.pointingHand.push(); cursorPushed = true }
        if !hand, cursorPushed { NSCursor.pop(); cursorPushed = false }
    }
}

/// A link's optional SF Symbol sits tight before its title.
private struct CCLinkLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.font(.cc(.inline, weight: .semibold))
            configuration.title
        }
    }
}

/// Translucent `.sb-add` button at the bottom of the sidebar.
struct SidebarAddButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SidebarAddButtonBody(configuration: configuration)
    }
}

private struct SidebarAddButtonBody: View {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    let configuration: ButtonStyle.Configuration

    var body: some View {
        let activeHover = hovered && isEnabled
        let label = configuration.label
            .font(.cc(.footnote, weight: .medium))
            .foregroundStyle(Palette.ink)
            .frame(maxWidth: .infinity)
            .frame(height: 32)

        Group {
            if #available(macOS 26.0, *) {
                label
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .contentShape(Capsule())
            } else {
                label
                    .background(
                        Capsule()
                            .fill(configuration.isPressed || activeHover ? AnyShapeStyle(Palette.controlSurface) : AnyShapeStyle(.regularMaterial))
                    )
                    .hairlineBorder(Capsule())
                    .contentShape(Capsule())
            }
        }
        .scaleEffect(configuration.isPressed ? 0.985 : 1)
        .opacity(isEnabled ? 1.0 : 0.45)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

/// Quiet 28×28 icon button (toolbar ellipsis, sheet close). Always visible; callers add `.help` and
/// `.accessibilityLabel`.
struct IconButtonStyle: ButtonStyle {
    var active = false
    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration, active: active)
    }
}

private struct IconButtonBody: View {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    let configuration: ButtonStyle.Configuration
    let active: Bool

    var body: some View {
        let lit = (hovered || active) && isEnabled
        let icon = configuration.label
            .foregroundStyle(lit ? Palette.ink : Palette.ink2)

        Group {
            if #available(macOS 26.0, *) {
                icon
                    .frame(width: 26, height: 26)
                    .background(
                        Circle()
                            .fill(lit || configuration.isPressed ? Palette.hairline2 : Palette.controlSurface)
                    )
                    .contentShape(Circle())
            } else {
                icon
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .fill(lit || configuration.isPressed ? Palette.controlSurface : .clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            }
        }
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

extension ButtonStyle where Self == CCButtonStyle {
    static var cc: CCButtonStyle { CCButtonStyle() }
    static var ccPrimary: CCButtonStyle { CCButtonStyle(kind: .primary) }
}

/// Secondary action menu harmonized with `.cc` buttons (26pt capsule on macOS 26+, continuous rounded rect on earlier macOS).
/// Uses `.menuStyle(.button)` + `.buttonStyle(.cc)` so the entire capsule shares exact hover/press chrome,
/// full-capsule hit testing, and a genuine native `NSMenu`.
struct CCActionMenu<Content: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    var accessibilityLabel: String?
    let content: Content

    init(_ title: String, accessibilityLabel: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.accessibilityLabel = accessibilityLabel
        self.content = content()
    }

    var body: some View {
        Menu {
            content
        } label: {
            HStack(spacing: 5) {
                Text(title)
                Image(systemName: "chevron.down")
                    .font(.cc(.inline, weight: .semibold))
                    .foregroundStyle(isEnabled ? Palette.ink2 : Palette.controlDisabledInk)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.cc)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(accessibilityLabel ?? title)
    }
}

extension ButtonStyle where Self == CCLinkButtonStyle {
    static var ccLink: CCLinkButtonStyle { CCLinkButtonStyle() }
    /// Neutral gray link for quiet, rarely needed actions (e.g. 移除 beside 更新).
    static var ccLinkQuiet: CCLinkButtonStyle { CCLinkButtonStyle(tint: Palette.ink2) }
}

/// `.note-box` (red / amber / neutral) with the design's leading icon (warn for amber, lock for neutral).
struct NoteBox: View {
    enum Tone { case red, amber, neutral }
    var tone: Tone
    var text: String
    /// Optional bold lead-in rendered before `text` (e.g. the account name).
    var attributed: AttributedString? = nil

    private var colors: (bg: Color, fg: Color, border: Color) {
        switch tone {
        case .red: return (Palette.dangerBg, Palette.dangerText, Palette.dangerBorder)
        case .amber: return (Palette.natBg, Palette.natText, Palette.natBorder)
        case .neutral: return (Palette.controlSurface, Palette.ink2, Palette.hairline)
        }
    }

    var body: some View {
        let c = colors
        HStack(alignment: .top, spacing: 8) {
            switch tone {
            case .amber: WarnIcon().padding(.top, 2)
            case .neutral: Image(systemName: "lock").font(.cc(.control, weight: .medium)).padding(.top, 2)
            case .red: EmptyView()
            }
            Group { if let attributed { Text(attributed) } else { Text(text) } }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.cc(.footnote))
        .lineSpacing(2)
        .foregroundStyle(c.fg)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(c.bg))
        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous), c.border)
    }
}

/// An inside hairline drawn as an even-odd filled ring. Offscreen `cacheDisplay` renders `strokeBorder`
/// with stray vertical lines along the shape's bounding box; a filled ring draws cleanly everywhere.
struct HairlineRing<S: InsettableShape>: Shape {
    var shape: S
    var width: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = shape.path(in: rect)
        path.addPath(shape.inset(by: width).path(in: rect))
        return path
    }
}

extension View {
    /// The shared 0.5pt border (docs/ux/README.md §5): use instead of `.overlay(shape.strokeBorder(...))`.
    func hairlineBorder<S: InsettableShape>(_ shape: S, _ color: Color = Palette.hairline, width: CGFloat = 0.5) -> some View {
        overlay(HairlineRing(shape: shape, width: width).fill(color, style: FillStyle(eoFill: true)).allowsHitTesting(false))
    }

    /// Adds a subtle capsule hairline around an OFF native small switch in Light Mode so it stays distinct on white cards.
    func lightSwitchOutline(isOn: Bool) -> some View {
        modifier(LightSwitchOutlineModifier(isOn: isOn))
    }
}

private struct LightSwitchOutlineModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var isOn: Bool

    func body(content: Content) -> some View {
        if colorScheme == .light && !isOn {
            content.hairlineBorder(Capsule(), Palette.controlOffBorder, width: 0.75)
        } else {
            content
        }
    }
}

/// `SVG_WARN`: amber triangle.
struct WarnIcon: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle")
            .font(.cc(.control, weight: .medium))
            .foregroundStyle(Palette.amberButton)
    }
}

/// `.default-pill` 「默认」 in the sidebar row.
struct DefaultPill: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text("默认")
            .font(.cc(.micro, weight: .semibold))
            .foregroundStyle(colorScheme == .dark ? Palette.defaultPillDarkInk : Palette.accent)
            .padding(.horizontal, 5.5)
            .frame(height: 16)
            .background(Capsule().fill(colorScheme == .dark ? Palette.defaultPillDarkSurface : Palette.accentSoft))
            .fixedSize()
    }
}

/// Red error bar: the full message on as many lines as it needs, selectable, with an optional copy button.
struct ErrorNote: View {
    var text: String
    var showCopy: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.cc(.footnote))
                .foregroundStyle(Palette.dangerText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if showCopy {
                HStack {
                    Spacer()
                    CCCopyLink(title: "复制错误信息") {
                        CCCopyLink.copyText(text)
                    }
                    .id(text)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.dangerBg))
    }
}

struct FolderIcon: View {
    private static let finderIcon: NSImage = {
        let img = NSWorkspace.shared.icon(for: .folder)
        img.size = NSSize(width: 18, height: 18)
        return img
    }()

    var body: some View {
        Image(nsImage: Self.finderIcon)
            .resizable()
            .interpolation(.high)
            .frame(width: 18, height: 18)
    }
}

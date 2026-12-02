import AppKit
import CCHCore
import SwiftUI
import UniformTypeIdentifiers

/// "Apple Sequoia Cool Mist" tokens from docs/design-demo.html.
enum Palette {
    static let ink = Color(hex: 0x1D1D1F)
    static let ink2 = Color(hex: 0x5E6673)
    static let ink3 = Color(hex: 0x8D96A4)
    static let hairline = Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.08)
    static let hairline2 = Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.13)
    static let planBadge = Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.06)
    static let segmentedTrack = Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.055)
    static let accent = Color(hex: 0x007AFF)
    static let accentHover = Color(hex: 0x0066D6)
    static let accentSoft = Color(hex: 0x007AFF).opacity(0.11)
    static let green = Color(hex: 0x28CD41)
    static let red = Color(hex: 0xE53935)
    static let amber = Color(hex: 0xB45309)
    static let amberSoft = Color(red: 245 / 255, green: 158 / 255, blue: 11 / 255).opacity(0.12)
    static let grayDot = Color(hex: 0xA3ACB9)
    static let canvas = Color(hex: 0xF5F6F9)
    static let sidebar = Color(red: 236 / 255, green: 241 / 255, blue: 249 / 255).opacity(0.68)
    static let warn = Color(hex: 0xF59E0B)
    /// `--amber-dot`: host_direct (本机网络) status dot.
    static let amberDot = Color(hex: 0xF59E0B)
    /// `.btn.amber` / nat banner (design-demo M2a).
    static let amberButton = Color(hex: 0xD97706)
    static let amberButtonHover = Color(hex: 0xB45309)
    static let natBg = Color(hex: 0xFFFBEB)
    static let natBorder = Color(hex: 0xFDE68A)
    static let natText = Color(hex: 0x92400E)
    static let natStrong = Color(hex: 0x78350F)

    static let redNS = NSColor(srgbRed: 0xE5 / 255, green: 0x39 / 255, blue: 0x35 / 255, alpha: 1)
    static let greenNS = NSColor(srgbRed: 0x28 / 255, green: 0xCD / 255, blue: 0x41 / 255, alpha: 1)
    static let grayNS = NSColor(srgbRed: 0xA3 / 255, green: 0xAC / 255, blue: 0xB9 / 255, alpha: 1)
    static let amberNS = NSColor(srgbRed: 0xF5 / 255, green: 0x9E / 255, blue: 0x0B / 255, alpha: 1)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

struct StatusDot: View {
    var color: Color
    var size: CGFloat = 7.5
    var halo: Bool = false

    var body: some View {
        ZStack {
            if halo {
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
    /// `podDotClass`: red (disconnected) / gray (stopped or offline) / amber halo (本机网络) / green halo.
    var dotColor: Color {
        if showsDisconnect { return Palette.red }
        if phase == .stopped || mode == .offline { return Palette.grayDot }
        if mode == .hostDirect || bootedMode == .hostDirect { return Palette.amberDot }
        return Palette.green
    }

    /// Halo only on a live green/amber dot.
    var dotHalo: Bool { !showsDisconnect && phase == .online && mode != .offline }

    /// The amber 本机网络 banner / chip: running on the Mac's network (VZNAT).
    var isHostDirectLive: Bool { vmState == .running && bootedMode == .hostDirect && !showsDisconnect }

    var city: String {
        switch mode {
        case .offline: return "未配置节点"
        case .hostDirect: return "本机网络 · 未隔离 IP"
        case .fixedNode: break
        }
        guard let loc = config.lastProbe?.location, !loc.isEmpty else { return "未检测" }
        return loc.split(separator: ",").first.map(String.init) ?? loc
    }

    /// Sidebar subtitle (`podSidebarSub`): 已暂停联网 / city · 已关机 / 已就绪 · 未配置节点 /
    /// 本机网络 · 未隔离 IP / city.
    var sidebarSubtitle: String {
        if vmState == .starting || bootText != nil { return "正在启动…" }
        if showsDisconnect { return "已暂停联网" }
        if phase == .stopped { return "\(city) · 已关机" }
        if mode == .offline { return "已就绪 · 未配置节点" }
        return city
    }

    var statusLabel: String {
        if showsDisconnect { return "已暂停联网" }
        if phase == .stopped { return "已关机" }
        if mode == .offline { return "已就绪 · 未配置节点" }
        return city
    }
}

/// Buttons matching `.btn`, `.btn.primary`, `.btn.danger`, `.btn.ghost` (sm & large sizes)
/// with hover states, subtle elevation, and proper disabled dimming.
struct CCButtonStyle: ButtonStyle {
    enum Kind { case normal, primary, danger, ghost, amber }
    var kind: Kind = .normal
    var large = false
    var tint: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        CCButtonBody(configuration: configuration, kind: kind, large: large, tint: tint)
    }
}

private struct CCButtonBody: View {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    let configuration: ButtonStyle.Configuration
    let kind: CCButtonStyle.Kind
    let large: Bool
    let tint: Color?

    var body: some View {
        let activeHover = hovered && isEnabled
        let pressed = configuration.isPressed && isEnabled
        let radius: CGFloat = large ? 8 : 6
        let bg: Color
        let fg: Color
        let shadowColor: Color

        switch kind {
        case .normal:
            bg = pressed ? Color(hex: 0xEEF1F5) : (activeHover ? Color(hex: 0xF6F8FB) : .white)
            fg = tint ?? Palette.ink
            shadowColor = Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(isEnabled ? 0.04 : 0)
        case .primary:
            bg = pressed ? Color(hex: 0x0055B8) : (activeHover ? Palette.accentHover : Palette.accent)
            fg = .white
            shadowColor = Palette.accent.opacity(isEnabled ? 0.25 : 0)
        case .danger:
            bg = pressed ? Color(hex: 0xB71C1C) : (activeHover ? Color(hex: 0xD32F2F) : Palette.red)
            fg = .white
            shadowColor = Palette.red.opacity(isEnabled ? 0.20 : 0)
        case .amber:
            bg = pressed ? Color(hex: 0x92400E) : (activeHover ? Palette.amberButtonHover : Palette.amberButton)
            fg = .white
            shadowColor = Palette.amberButton.opacity(isEnabled ? 0.25 : 0)
        case .ghost:
            bg = pressed ? Palette.hairline : (activeHover ? Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.05) : .clear)
            fg = tint ?? (activeHover ? Palette.ink : Palette.ink2)
            shadowColor = .clear
        }

        return configuration.label
            .font(.system(size: large ? 13 : 12, weight: .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, kind == .ghost ? 8 : (large ? 14 : 10))
            .frame(height: large ? 36 : 26)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(bg)
                    .shadow(color: shadowColor, radius: kind == .normal ? 1 : 2, x: 0, y: 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(kind == .normal ? Palette.hairline2 : .clear, lineWidth: 0.5)
            )
            .scaleEffect(pressed ? 0.98 : 1)
            .opacity(isEnabled ? 1.0 : 0.42)
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

/// Translucent `.sb-add` button at the bottom of the sidebar.
struct SidebarAddButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SidebarAddButtonBody(configuration: configuration)
    }
}

private struct SidebarAddButtonBody: View {
    @State private var hovered = false
    let configuration: ButtonStyle.Configuration

    var body: some View {
        let bgOpacity: Double = configuration.isPressed ? 0.84 : (hovered ? 0.96 : 0.72)
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Palette.ink)
            .frame(maxWidth: .infinity)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(bgOpacity))
                    .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.05), radius: 2, x: 0, y: 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Palette.hairline2, lineWidth: 0.5)
            )
            .overlay(alignment: .top) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.85), lineWidth: 0.5)
                    .mask(alignment: .top) { Rectangle().frame(height: 1) }
            }
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

/// Quiet 28×28 icon button matching `.icon-btn` (toolbar ellipsis, sheet close).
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
        configuration.label
            .foregroundStyle(lit ? Palette.ink : Palette.ink2)
            .frame(width: 28, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(configuration.isPressed ? 0.09 : (lit ? 0.06 : 0)))
            )
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

extension ButtonStyle where Self == CCButtonStyle {
    static var cc: CCButtonStyle { CCButtonStyle() }
    static var ccPrimary: CCButtonStyle { CCButtonStyle(kind: .primary) }
    static var ccDanger: CCButtonStyle { CCButtonStyle(kind: .danger) }
    static var ccGhost: CCButtonStyle { CCButtonStyle(kind: .ghost) }
    static var ccAmber: CCButtonStyle { CCButtonStyle(kind: .amber) }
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
        case .red: return (Color(hex: 0xFEF2F2), Color(hex: 0x991B1B), Color(hex: 0xFECACA))
        case .amber: return (Palette.natBg, Palette.natText, Palette.natBorder)
        case .neutral: return (Color(hex: 0xF4F6F9), Palette.ink2, Palette.hairline)
        }
    }

    var body: some View {
        let c = colors
        HStack(alignment: .top, spacing: 8) {
            switch tone {
            case .amber: WarnIcon().padding(.top, 2)
            case .neutral: Image(systemName: "lock").font(.system(size: 11.5, weight: .medium)).padding(.top, 2)
            case .red: EmptyView()
            }
            Group { if let attributed { Text(attributed) } else { Text(text) } }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12.5))
        .lineSpacing(2)
        .foregroundStyle(c.fg)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(c.bg))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(c.border, lineWidth: 0.5))
    }
}

/// `SVG_WARN`: amber triangle.
struct WarnIcon: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Palette.amberButton)
    }
}

/// `.default-pill` 「默认」 in the sidebar row.
struct DefaultPill: View {
    var body: some View {
        Text("默认")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Palette.accent)
            .padding(.horizontal, 5.5)
            .frame(height: 16)
            .background(Capsule().fill(Palette.accentSoft))
            .fixedSize()
    }
}

/// Red error bar: the full message on as many lines as it needs, selectable, with a copy button.
struct ErrorNote: View {
    var text: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(Color(hex: 0x991B1B))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Spacer()
                Button(copied ? "已复制" : "复制错误信息") {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                    copied = true
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color(hex: 0x991B1B).opacity(0.85))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: 0xFEF2F2)))
        .onChange(of: text) { copied = false }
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

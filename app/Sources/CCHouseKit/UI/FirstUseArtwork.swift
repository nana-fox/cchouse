import SwiftUI

/// The two workspaces in the setup assistant, drawn at native resolution.
struct FirstUseArtwork: View {
    let personal: String
    let work: String

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0xD8E6FC), Color(hex: 0xE7EDF8), Color(hex: 0xF1ECE5)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Color(hex: 0xF9EBD2), .clear], center: UnitPoint(x: 0.86, y: 0.1),
                           startRadius: 8, endRadius: 240)
            Canvas { context, size in
                var grid = Path()
                for x in stride(from: 0, through: size.width, by: 24) {
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                }
                for y in stride(from: 0, through: size.height, by: 24) {
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(grid, with: .color(.white.opacity(0.3)), lineWidth: 1)
            }
            .mask(LinearGradient(colors: [.white, .clear], startPoint: .leading, endPoint: .trailing))
            window(front: false, label: personal)
                .rotationEffect(.degrees(5)).offset(x: 39, y: -4)
            window(front: true, label: work)
                .rotationEffect(.degrees(-6)).offset(x: -39, y: 7)
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 23, weight: .medium)).foregroundStyle(Color(hex: 0x685131))
                .frame(width: 42, height: 42)
                .background(Color(hex: 0xF5DEB5), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.65), lineWidth: 2))
                .shadow(color: .brown.opacity(0.2), radius: 4, y: 3)
                .rotationEffect(.degrees(6)).offset(x: 49, y: 30)
        }
        .frame(maxWidth: .infinity).frame(height: 156)
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Color(hex: 0xD7DFEC)))
        .accessibilityHidden(true)
    }

    private func window(front: Bool, label: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 3) {
                ForEach(0..<3) { _ in Circle().fill(Color(hex: 0x9AAABD)).frame(width: 4, height: 4) }
            }
            Label(label, systemImage: front ? "briefcase" : "person")
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: front ? .leading : .trailing)
            if front {
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().frame(width: 66, height: 4)
                    Capsule().frame(width: 43, height: 4)
                }.foregroundStyle(Color(hex: 0xBCCBE0))
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(width: 168, height: front ? 96 : 90)
        .foregroundStyle(front ? Color(hex: 0x263957) : .white)
        .background(LinearGradient(colors: front ? [Color(hex: 0xFDFEFE), Color(hex: 0xF0F5FF)]
                                                 : [Color(hex: 0x284365), Color(hex: 0x152845)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color(hex: front ? 0xB4C7DF : 0x324B6B)))
        .shadow(color: Color(hex: 0x334C78).opacity(0.19), radius: 6, y: 5)
    }
}

/// The six tiles and dot field from the prototype's navigation rail.
struct FirstUseSidebarArtwork: View {
    var body: some View {
        Canvas { context, size in
            for x in stride(from: 6, to: size.width, by: 14) {
                for y in stride(from: 6, to: size.height, by: 14) {
                    let alpha = 0.22 * y / size.height
                    context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.5, height: 1.5)),
                                 with: .color(.white.opacity(alpha)))
                }
            }
            context.translateBy(x: size.width / 2, y: size.height / 2 + 5)
            context.rotate(by: .degrees(-9))
            let centers = [CGPoint(x: -23, y: -39), CGPoint(x: 27, y: -39),
                           CGPoint(x: -48, y: 4), CGPoint(x: 2, y: 4),
                           CGPoint(x: -23, y: 47), CGPoint(x: 27, y: 47)]
            for (index, center) in centers.enumerated() {
                var tile = Path()
                for side in 0..<6 {
                    let a = CGFloat(side) * .pi / 3 - .pi / 2
                    let point = CGPoint(x: center.x + 27 * cos(a), y: center.y + 27 * sin(a))
                    if side == 0 { tile.move(to: point) } else { tile.addLine(to: point) }
                }
                tile.closeSubpath()
                let colors = index == 1 ? [Color(hex: 0xFFECD1), Color(hex: 0xD6A464)]
                                        : [Color(hex: 0xE5EFFF), Color(hex: 0x86A9E0)]
                context.fill(tile, with: .linearGradient(Gradient(colors: colors),
                             startPoint: CGPoint(x: center.x - 20, y: center.y - 18),
                             endPoint: CGPoint(x: center.x + 20, y: center.y + 18)))
            }
        }.frame(height: 163).accessibilityHidden(true)
    }
}

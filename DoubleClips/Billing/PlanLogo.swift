import SwiftUI

/// A plan's name as its logo, the same in every Van Vat product: the feather V, whose feather reaches over the first letter, then the
/// name in the metal of the plan. Free is iron grey, Personal bronze, Pro silver, Business gold.
struct PlanLogo: View {
    let key: String
    let name: String
    @ScaledMetric private var em: CGFloat
    @Environment(\.colorScheme) private var scheme

    /// `name`: what the server calls the plan.
    init(key: String, name: String, size: CGFloat = 22) {
        self.key = key
        self.name = PlanLook.shortName(name)
        _em = ScaledMetric(wrappedValue: size, relativeTo: .title3)
    }

    var body: some View {
        let dark = scheme == .dark
        // 1 em = 136 units of the drawing. The letters stand on the foot of the V and start under the feather.
        HStack(alignment: .firstTextBaseline, spacing: -0.68 * em) {
            ZStack {
                PlanMark(path: PlanMark.stem).fill(stem(dark))
                PlanMark(path: PlanMark.feather).fill(LinearGradient(
                    colors: (dark ? [0xF0ABFC, 0xC4B5FD, 0xA5F3FC, 0x7DD3FC, 0xDBEAFE] : [0xB455B8, 0x797DC6, 0x5BBBD7, 0x407BCE, 0x3353BD]).map(Color.init(plan:)),
                    startPoint: PlanMark.point(446.6, 86.8), endPoint: PlanMark.point(199.8, 294)))
            }
            .frame(width: PlanMark.box.width / 136 * em, height: PlanMark.box.height / 136 * em)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
            Text(verbatim: name)
                .font(.system(size: em, weight: .bold))
                .foregroundStyle(letters(dark))
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: PlanLook.fullName(key, name)))
    }

    private func stem(_ dark: Bool) -> LinearGradient {
        let tone = PlanLook.tone(key, dark: dark)
        let band = key == "business" ? Color(plan: dark ? 0xFFF3BF : 0xD9A520) : tone
        return LinearGradient(stops: [.init(color: tone, location: 0.1), .init(color: band, location: 0.45), .init(color: tone, location: 0.85)],
                              startPoint: PlanMark.point(184, 201), endPoint: PlanMark.point(290, 330))
    }

    private func letters(_ dark: Bool) -> LinearGradient {
        let colors: [Color]
        switch key {
        case "pro": colors = (dark ? [0xB9C6D6, 0xFFFFFF, 0xB9C6D6] : [0x475A73, 0x5F7390, 0x475A73]).map(Color.init(plan:))
        case "business": colors = (dark ? [0xE0AB1E, 0xF2C94C, 0xFFFBE6, 0xF2C94C, 0xE0AB1E] : [0x855C00, 0xA27103, 0xC28E0C, 0xA27103, 0x855C00]).map(Color.init(plan:))
        default: colors = [PlanLook.tone(key, dark: dark)]
        }
        return LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
    }
}

/// Names and colours of the plans.
enum PlanLook {
    static func shortName(_ name: String) -> String { name.hasPrefix("VanVat ") ? String(name.dropFirst(7)) : name }

    /// For plain text, "VanVat Pro". A plan this app doesn't know keeps the name it has.
    static func fullName(_ key: String, _ name: String) -> String {
        ["free", "personal", "pro", "business"].contains(key) ? "VanVat " + shortName(name) : name
    }

    /// Readable as text on the app's surfaces.
    static func tone(_ key: String, dark: Bool) -> Color {
        switch key {
        case "personal": return Color(plan: dark ? 0xDDA06B : 0x8C5426)
        case "pro": return Color(plan: dark ? 0xD5DEEA : 0x475A73)
        case "business": return Color(plan: dark ? 0xF2C94C : 0x8A6200)
        default: return Color(plan: dark ? 0x8A8C90 : 0x56585C)
        }
    }

    /// Laid over a card: a breath of the plan's colour.
    static func tint(_ key: String, dark: Bool) -> Color {
        key == "business" ? Color(plan: 0xF0C33C).opacity(0.14) : tone(key, dark: dark).opacity(0.06)
    }

    /// What is written on a button in the tone.
    static func onTone(dark: Bool) -> Color { dark ? Color(plan: 0x1B1B1D) : .white }

    /// One line about who the plan is for.
    static func about(_ tier: PlanTier) -> LocalizedStringKey {
        switch tier {
        case .personal: return "For your own photos, documents and backups."
        case .pro: return "For creators, video editors and shop owners."
        case .business: return "For teams and large shops: many people, many files."
        }
    }
}

private extension Color {
    init(plan rgb: Int) {
        self.init(.sRGB, red: Double(rgb >> 16 & 255) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

/// A part of the feather V, scaled from the drawing's box to the frame.
private struct PlanMark: Shape {
    let path: Path

    static let box = CGRect(x: 180, y: 105, width: 268, height: 257)
    static func point(_ x: CGFloat, _ y: CGFloat) -> UnitPoint { UnitPoint(x: (x - box.minX) / box.width, y: (y - box.minY) / box.height) }

    func path(in rect: CGRect) -> Path {
        path.applying(CGAffineTransform(translationX: -Self.box.minX, y: -Self.box.minY)
            .concatenating(CGAffineTransform(scaleX: rect.width / Self.box.width, y: rect.height / Self.box.height)))
    }

    static let stem = Path { p in
        p.move(to: CGPoint(x: 184, y: 201))
        p.addLine(to: CGPoint(x: 223, y: 201))
        p.addLine(to: CGPoint(x: 268, y: 306))
        p.addQuadCurve(to: CGPoint(x: 250, y: 357), control: CGPoint(x: 262, y: 332))
        p.closeSubpath()
    }

    /// One move, then curves: every piece after a "C" is three points.
    static let feather: Path = {
        let pieces = outline.dropFirst().dropLast().split(separator: "C").map { piece -> [CGPoint] in
            let n = piece.split(separator: " ").compactMap { Double($0) }
            return stride(from: 0, to: n.count - 1, by: 2).map { CGPoint(x: n[$0], y: n[$0 + 1]) }
        }
        return Path { p in
            p.move(to: pieces[0][0])
            for c in pieces.dropFirst() where c.count == 3 { p.addCurve(to: c[2], control1: c[0], control2: c[1]) }
            p.closeSubpath()
        }
        .applying(CGAffineTransform(a: 0.86004, b: 0.00027, c: -0.00027, d: 0.86004, tx: 62.96, ty: 52.285))
    }()

    private static let outline = "M235.03 360.74C235.01 360.39 234.47 359.9 234.46 359.38C234.29 352.36 239.75 338.11 242.1 331.12C260.33 277.03 289.36 226.19 323.82 180.82C333.78 167.72 344.27 154.96 354.94 142.44C359.72 136.84 365.68 131.12 369.6 125.51C331.91 157.64 301.35 198.73 275.59 240.75C270.22 249.51 265.42 258.75 260.74 267.91C259.11 271.1 254.08 282.92 252.4 284.8C252.05 285.19 251.26 285.12 251.05 285.36C250.9 285.09 250.15 284.97 249.92 284.46C247.81 279.78 247.48 272.99 246.87 267.91C243.17 236.75 253.46 205.74 268.58 178.87C271.1 174.38 278.03 161.79 281.95 159.13C282.23 158.95 282.68 159.2 282.94 158.99C284.46 168.38 283.06 178.36 285.48 187.97C287.54 179.5 288.12 169.77 290.87 161.03C297.07 141.39 309.48 126.07 325.09 112.97C329.72 109.08 334.24 105.2 339.54 102.97C338.93 110.55 336.56 118.2 336.81 126C341.53 116.57 344.63 105.62 351.99 97.26C356.59 92.04 361.93 87.36 367.91 83.76C385.54 73.12 426.88 60.55 447.02 63.48C446.87 63.77 447.15 64.43 446.88 64.92C444.91 68.43 441.58 71.33 439.3 74.68C436.34 79.03 433.97 83.96 431.82 88.75C420.97 112.92 422.86 128.23 397.87 144.22C391.16 148.52 383 151.74 376.81 155.76C383.22 155.52 389.7 154.22 395.76 151.97C399.21 150.68 403.54 147.51 407.2 147.24C407.52 147.22 407.77 147.69 408.09 147.63C404.92 157.8 398.79 168.15 392.95 177.21C378.11 200.25 361.03 216.92 335.7 228.08C330.09 230.55 324.12 232.29 318.45 234.48C327.22 235.42 337.15 234.17 345.76 231.38C349.42 230.19 353.06 227.77 356.8 227C357.3 226.9 357.93 227.32 358.22 227.28C348.68 248.16 320.48 272.71 300.31 283.53C295.15 286.31 289.95 288.76 284.42 290.73C280.58 292.1 276.3 293 272.69 294.91C271.22 295.69 270.09 296.83 269.21 298.22C263.66 306.97 259.57 320.68 256.24 330.62C251.9 343.58 249.43 355.84 235.03 360.74Z"
}

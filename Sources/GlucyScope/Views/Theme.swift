import SwiftUI

// MARK: - Adaptive palette (AGENTS.md §4.1)

public struct Palette: Sendable {
    public let line: Color
    public let fill: Color
    public let high: Color
    public let low: Color
    public let refHigh: Color
    public let refLow: Color
    public let textMain: Color
    public let textDim: Color
    public let textLabel: Color
    public let grid: Color
    public let background: Color

    public static let dark = Palette(
        line: Color(hex: "#66D9EF"),
        fill: Color(hex: "#66D9EF"),
        high: Color(hex: "#FFDC9E"),
        low: Color(hex: "#FF9999"),
        refHigh: Color(hex: "#FFDA8B"),
        refLow: Color(hex: "#FF6666"),
        textMain: Color(hex: "#FFFFFF"),
        textDim: Color(hex: "#AAAAAA"),
        textLabel: Color(hex: "#888888"),
        grid: Color(hex: "#333333"),
        background: Color(hex: "#1E1E1E")
    )

    public static let light = Palette(
        line: Color(hex: "#0088AA"),
        fill: Color(hex: "#0088AA"),
        high: Color(hex: "#E69138"),
        low: Color(hex: "#CC0000"),
        refHigh: Color(hex: "#E69138"),
        refLow: Color(hex: "#CC0000"),
        textMain: Color(hex: "#000000"),
        textDim: Color(hex: "#555555"),
        textLabel: Color(hex: "#666666"),
        grid: Color(hex: "#CCCCCC"),
        background: Color.white
    )

    public static func current(_ scheme: ColorScheme) -> Palette {
        scheme == .dark ? .dark : .light
    }
}

public extension Color {
    init(hex: String) {
        let h = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: h).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch h.count {
        case 3: // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RRGGBB
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // AARRGGBB
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (255, 128, 128, 128)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}

public enum ThemeFont {
    /// Numeric/typeface style across the app. This intentionally resolves to
    /// stock San Francisco (proportional): column alignment for digits comes
    /// from `.monospacedDigit()` applied at the container level wherever a
    /// column of numbers must line up (stream rows, stats footer, readout).
    /// (Kept under the historic `mono` name to avoid churning call sites.)
    public static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    public static func ui(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }
}

public extension View {
    /// Glucose-aware value color.
    func glucoseForeground(mmol: Double, low: Double, high: Double, palette: Palette) -> some View {
        let c: Color = mmol < low ? palette.low : (mmol > high ? palette.high : palette.textMain)
        return self.foregroundStyle(c)
    }
}

import SwiftUI

// MARK: - Sparkline (shared by the app glance panel and the widget appex)

/// Lightweight glucose curve: filled area + line + end dot.
/// Values are mg/dL; `useMmol` only changes the displayed scale.
public struct Sparkline: View {
    public var valuesMgdl: [Double]
    public var useMmol: Bool
    public var color: Color
    public var lineWidth: CGFloat

    public init(valuesMgdl: [Double], useMmol: Bool, color: Color, lineWidth: CGFloat = 2) {
        self.valuesMgdl = valuesMgdl
        self.useMmol = useMmol
        self.color = color
        self.lineWidth = lineWidth
    }

    public var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                guard valuesMgdl.count >= 2, size.width > 4, size.height > 4 else { return }
                let vals = useMmol ? valuesMgdl.map { $0 / GlucoseEntry.mgdlToMmol } : valuesMgdl
                guard let lo = vals.min(), let hi = vals.max() else { return }
                let span = max(hi - lo, 0.3)
                func pt(_ i: Int) -> CGPoint {
                    CGPoint(
                        x: size.width * CGFloat(i) / CGFloat(vals.count - 1),
                        y: size.height - CGFloat((vals[i] - lo) / span) * (size.height - 6) - 3
                    )
                }
                var path = Path()
                path.move(to: pt(0))
                for i in 1..<vals.count { path.addLine(to: pt(i)) }
                var fill = path
                fill.addLine(to: CGPoint(x: size.width, y: size.height))
                fill.addLine(to: CGPoint(x: 0, y: size.height))
                fill.closeSubpath()
                ctx.fill(fill, with: .linearGradient(
                    Gradient(colors: [color.opacity(0.28), color.opacity(0.03)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                ))
                ctx.stroke(path, with: .color(color), lineWidth: lineWidth)
                let end = pt(vals.count - 1)
                ctx.fill(
                    Path(ellipseIn: CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6)),
                    with: .color(color)
                )
            }
        }
    }
}

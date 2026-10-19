import SwiftUI

// MARK: - MenuBarLabelView (status bar item)
//
// The value and trend arrow are fused into a SINGLE Text: the arrow can
// never be dropped independently of the value by layout, truncation, or
// status-item rendering — if the value is visible, the arrow is visible.

struct MenuBarLabelView: View {
    @Environment(GlucoseStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = Palette.current(colorScheme)
        let useMmol = store.config.useMmol
        if let latest = store.latestEntry {
            let m = store.latestMetrics
            let stale = store.isStale
            // Engine always yields a TrendState; the guard below is belt and
            // braces against any empty string reaching the status item.
            let arrow = m.trendArrow.isEmpty ? "→" : m.trendArrow
            HStack(spacing: 4) {
                Text("\(latest.formattedValue(useMmol: useMmol)) \(arrow)")
                    .font(ThemeFont.mono(13, weight: .semibold))
                    .glucoseForeground(mmol: latest.mmol, low: store.config.lowThreshold, high: store.config.highThreshold, palette: palette)
                if store.config.showDeltaInMenuBar {
                    let d = useMmol ? m.delta5mMmol : m.delta5mMmol * GlucoseEntry.mgdlToMmol
                    Text(useMmol ? String(format: "%+.1f", d) : String(format: "%+.0f", d))
                        .font(ThemeFont.mono(11))
                        .foregroundStyle(palette.textLabel)
                }
                if stale {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                        .help("Stale: no fresh reading")
                }
            }
            .monospacedDigit()
            .help("\(m.trendName) · \(String(format: "%+.2f mg/dL/min", m.slopeMgdlPerMin))")
        } else {
            HStack(spacing: 4) {
                Text("--")
                    .font(ThemeFont.mono(13, weight: .semibold))
                    .foregroundStyle(palette.textDim)
                if let err = store.lastError {
                    Circle().fill(Color.red).frame(width: 6, height: 6).help(err)
                }
            }
        }
    }
}

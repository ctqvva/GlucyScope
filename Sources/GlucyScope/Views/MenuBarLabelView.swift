import SwiftUI

// MARK: - MenuBarLabelView (status bar item)
//
// The value and trend arrow are fused into a SINGLE Text: the arrow can
// never be dropped independently of the value by layout, truncation, or
// status-item rendering — if the value is visible, the arrow is visible.

struct MenuBarLabelView: View {
    @Environment(GlucoseStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @State private var staleTickOrigin = Date()

    var body: some View {
        let palette = Palette.current(colorScheme)
        let useMmol = store.config.useMmol
        if !store.comparisonReadings.isEmpty {
            TimelineView(.periodic(from: staleTickOrigin, by: 30)) { context in
                MenuSensorValues(readings: store.comparisonReadings, useMmol: useMmol, now: context.date,
                                 low: store.config.lowThreshold, high: store.config.highThreshold, palette: palette)
            }
        } else if let latest = store.latestEntry {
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


// The same view is exercised by the synthetic menu-bar render test.
struct MenuSensorValues: View {
    let readings: [GlanceSnapshot.SensorReading]
    let useMmol: Bool
    let now: Date
    let low: Double
    let high: Double
    let palette: Palette

    var body: some View {
        // The native MenuBarExtra measures one Text, just like single-sensor
        // mode. Adding a sensor changes its content rather than adding views
        // to an already-open status item's label.
        Text(statusText)
            .font(ThemeFont.mono(13, weight: .semibold))
            .monospacedDigit()
            .help(accessibilitySummary)
            .accessibilityLabel(accessibilitySummary)
    }

    var statusText: AttributedString {
        var label = AttributedString()
        for reading in readings {
            if !label.characters.isEmpty {
                var separator = AttributedString(" · ")
                separator.foregroundColor = palette.textLabel
                label += separator
            }
            let stale = reading.isStale(at: now)
            var value = AttributedString(readout(reading))
            if stale {
                value.foregroundColor = palette.textDim
            } else if let latest = reading.latest {
                let mmol = latest.sgv / GlucoseEntry.mgdlToMmol
                value.foregroundColor = mmol < low ? palette.low : mmol > high ? palette.high : palette.textMain
            }
            label += value
            if stale {
                var marker = AttributedString(" ◷")
                marker.foregroundColor = .orange
                label += marker
            }
        }
        return label
    }

    private func readout(_ reading: GlanceSnapshot.SensorReading) -> String {
        let value = reading.latest?.formattedValue(useMmol: useMmol) ?? "–"
        guard !reading.isStale(at: now), let arrow = reading.latest?.arrow, !arrow.isEmpty else { return value }
        return "\(value) \(arrow)"
    }

    private var accessibilitySummary: String {
        readings.map { reading in
            let status = reading.isStale(at: now) ? ", \(reading.statusLabel)" : ""
            return "\(reading.family), \(reading.label), \(readout(reading))\(status)"
        }.joined(separator: "; ")
    }
}

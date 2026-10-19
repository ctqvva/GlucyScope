import SwiftUI
import WidgetKit

// MARK: - GlucyScope widgets (Small / Medium / Large + accessories)
//
// Dumb renderers over GlanceSnapshot (precomputed by the app on every poll).
// Static configuration (no intents): units/thresholds ride inside the
// snapshot, so the widget never touches preferences or history.

// MARK: Timeline

struct GlanceEntry: TimelineEntry {
    let date: Date
    let snapshot: GlanceSnapshot
}

struct GlanceProvider: TimelineProvider {
    func placeholder(in context: Context) -> GlanceEntry {
        GlanceEntry(date: Date(), snapshot: .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (GlanceEntry) -> Void) {
        completion(GlanceEntry(date: Date(), snapshot: GlanceSnapshotStore.read() ?? .sample))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<GlanceEntry>) -> Void) {
        let snapshot = GlanceSnapshotStore.read() ?? .sample
        // 15-minute slots for 2 hours; the app also pokes reloads on new data.
        var entries: [GlanceEntry] = []
        for step in 0..<8 {
            entries.append(GlanceEntry(
                date: Date().addingTimeInterval(Double(step) * 15 * 60),
                snapshot: snapshot
            ))
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

// MARK: Shared bits

private extension GlanceSnapshot.Latest {
    var ageMinutes: Double {
        max(0, Date().timeIntervalSince(timestamp) / 60.0)
    }
}

private struct Sparkline: View {
    var valuesMgdl: [Double]
    var useMmol: Bool
    var color: Color

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                guard valuesMgdl.count >= 2, size.width > 4, size.height > 4 else { return }
                let vals = useMmol ? valuesMgdl.map { $0 / 18.0 } : valuesMgdl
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
                ctx.stroke(path, with: .color(color), lineWidth: 2)
                let end = pt(vals.count - 1)
                ctx.fill(
                    Path(ellipseIn: CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6)),
                    with: .color(color)
                )
            }
        }
    }
}

private func glanceColor(_ tone: GlanceTone, palette: Palette) -> Color {
    switch tone {
    case .low: return palette.low
    case .high: return palette.high
    case .inRange: return palette.textMain
    }
}

// MARK: Small — value + arrow + delta + sparkline

struct GlucySmallView: View {
    var entry: GlanceEntry
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = Palette.current(scheme)
        let snap = entry.snapshot
        VStack(alignment: .leading, spacing: 0) {
            if let latest = snap.latest {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(latest.formattedValue(useMmol: snap.useMmol))
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(glanceColor(snap.valueColor(sgv: latest.sgv), palette: palette))
                    Text(latest.arrow)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                }
                Text("\(latest.formattedDelta(useMmol: snap.useMmol)) · \(latest.trendName)")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textLabel)
                    .monospacedDigit()
                if latest.ageMinutes > 10 {
                    Text("stale \(Int(latest.ageMinutes))m")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                }
            } else {
                Text("--")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(palette.textDim)
            }
            Spacer(minLength: 4)
            Sparkline(valuesMgdl: snap.sparkMgdl, useMmol: snap.useMmol, color: palette.line)
                .frame(minHeight: 30)
        }
        .padding(12)
    }
}

// MARK: Medium — value block + chart + stats

struct GlucyMediumView: View {
    var entry: GlanceEntry
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = Palette.current(scheme)
        let snap = entry.snapshot
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if let latest = snap.latest {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(latest.formattedValue(useMmol: snap.useMmol))
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundStyle(glanceColor(snap.valueColor(sgv: latest.sgv), palette: palette))
                        Text(latest.arrow)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                    }
                    Text("\(latest.formattedDelta(useMmol: snap.useMmol)) (5m)")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textLabel)
                        .monospacedDigit()
                    if latest.ageMinutes > 10 {
                        Text("stale \(Int(latest.ageMinutes))m")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                if let s = snap.stats {
                    Text(String(format: "TIR %.0f%% · A1C %.1f%%", s.tirInPercent, s.eA1C))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textDim)
                        .monospacedDigit()
                }
            }
            .frame(maxWidth: 130, alignment: .leading)
            Sparkline(valuesMgdl: snap.sparkMgdl, useMmol: snap.useMmol, color: palette.line)
        }
        .padding(14)
    }
}

// MARK: Large — header + chart + KPI grid

struct GlucyLargeView: View {
    var entry: GlanceEntry
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = Palette.current(scheme)
        let snap = entry.snapshot
        VStack(alignment: .leading, spacing: 8) {
            if let latest = snap.latest {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(latest.formattedValue(useMmol: snap.useMmol))
                        .font(.system(size: 38, weight: .semibold))
                        .foregroundStyle(glanceColor(snap.valueColor(sgv: latest.sgv), palette: palette))
                    Text(latest.arrow)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                    Text("\(latest.formattedDelta(useMmol: snap.useMmol)) (5m)")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.textLabel)
                        .monospacedDigit()
                    Spacer()
                    if latest.ageMinutes > 10 {
                        Text("stale")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }
            }
            Sparkline(valuesMgdl: snap.sparkMgdl, useMmol: snap.useMmol, color: palette.line)
                .frame(minHeight: 90)
            if let s = snap.stats {
                HStack(spacing: 18) {
                    kpi("TIR", String(format: "%.0f%%", s.tirInPercent), palette)
                    kpi("eA1C", String(format: "%.1f%%", s.eA1C), palette)
                    kpi("Avg", snap.useMmol
                        ? String(format: "%.1f", s.meanMgdl / 18.0)
                        : String(format: "%.0f", s.meanMgdl), palette)
                    Spacer()
                    Text("\(snap.historyCount) readings")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textLabel)
                }
                .monospacedDigit()
            }
        }
        .padding(16)
    }

    private func kpi(_ title: String, _ value: String, _ palette: Palette) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 10, weight: .medium)).foregroundStyle(palette.textLabel)
            Text(value).font(.system(size: 15, weight: .semibold)).foregroundStyle(palette.textMain)
        }
    }
}

// MARK: Widget definitions

struct GlucySmall: Widget {
    let kind = "com.glucyscope.glance.small"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: GlanceProvider()) { entry in
            GlucySmallView(entry: entry)
                .containerBackground(for: .widget) { Color(nsColor: .windowBackgroundColor) }
        }
        .configurationDisplayName("Glucose")
        .description("Current reading, trend arrow, and recent curve.")
        .supportedFamilies([.systemSmall])
    }
}

struct GlucyMedium: Widget {
    let kind = "com.glucyscope.glance.medium"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: GlanceProvider()) { entry in
            GlucyMediumView(entry: entry)
                .containerBackground(for: .widget) { Color(nsColor: .windowBackgroundColor) }
        }
        .configurationDisplayName("Glucose + Stats")
        .description("Reading, trend, curve, and 24-hour stats.")
        .supportedFamilies([.systemMedium])
    }
}

struct GlucyLarge: Widget {
    let kind = "com.glucyscope.glance.large"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: GlanceProvider()) { entry in
            GlucyLargeView(entry: entry)
                .containerBackground(for: .widget) { Color(nsColor: .windowBackgroundColor) }
        }
        .configurationDisplayName("Glucose Workbench")
        .description("Reading, curve, and clinical indicators.")
        .supportedFamilies([.systemLarge])
    }
}

@main
struct GlucyWidgets: WidgetBundle {
    var body: some Widget {
        GlucySmall()
        GlucyMedium()
        GlucyLarge()
    }
}

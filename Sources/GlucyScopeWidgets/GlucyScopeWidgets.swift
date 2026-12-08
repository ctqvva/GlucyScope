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
        // Explicit entries at each sensor's stale boundary even if the app
        // stops running; WidgetKit can otherwise keep a fresh-looking value.
        let now = Date()
        let slots = snapshot.timelineDates(from: now)
        let entries = slots.map { GlanceEntry(date: $0, snapshot: snapshot) }
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

// MARK: Shared bits

private extension GlanceSnapshot {
    var canShowPrimaryChart: Bool {
        sensorReadings?.contains { $0.isPrimary == true } ?? true
    }
}

private extension GlanceSnapshot.Latest {
    func ageMinutes(at date: Date) -> Double {
        max(0, date.timeIntervalSince(timestamp) / 60.0)
    }
}

private struct GlanceStats: View {
    var entry: GlanceEntry
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let palette = Palette.current(scheme)
        let snap = entry.snapshot
        HStack(spacing: 14) {
            if let s = snap.stats {
                VStack(alignment: .leading, spacing: 0) {
                    Text("TIR").font(.system(size: 9, weight: .medium)).foregroundStyle(palette.textLabel)
                    Text(String(format: "%.0f%%", s.tirInPercent)).font(.system(size: 14, weight: .semibold)).foregroundStyle(palette.textMain)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text("eA1C").font(.system(size: 9, weight: .medium)).foregroundStyle(palette.textLabel)
                    Text(String(format: "%.1f%%", s.eA1C)).font(.system(size: 14, weight: .semibold)).foregroundStyle(palette.textMain)
                }
            }
        }
        .monospacedDigit()
    }
}

private func glanceColor(_ tone: GlanceTone, palette: Palette) -> Color {
    switch tone {
    case .low: return palette.low
    case .high: return palette.high
    case .inRange: return palette.textMain
    }
}

// Shared reading grid keeps identical sensor ordering in the menu bar and in all widgets.
struct MultiSensorGlance: View {
    let readings: [GlanceSnapshot.SensorReading]
    let entry: GlanceEntry
    let palette: Palette
    var small = false

    var body: some View {
        let count = small ? min(4, readings.count) : readings.count
        let columns = min(small ? 2 : 4, count)
        VStack(alignment: .leading, spacing: 3) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 32), spacing: 6, alignment: .leading), count: columns),
                      alignment: .leading, spacing: small ? 4 : 8) {
                ForEach(readings.prefix(count)) { reading in
                    sensorBlock(reading)
                }
            }
            if count < readings.count {
                Text("+\(readings.count - count) more in the menu bar")
                    .font(.system(size: 9))
                    .foregroundStyle(palette.textDim)
                    .lineLimit(1)
            }
        }
        .monospacedDigit()
    }

    private func sensorBlock(_ reading: GlanceSnapshot.SensorReading) -> some View {
        let stale = reading.isStale(at: entry.date)
        let snap = entry.snapshot
        let latest = reading.latest
        let uniqueFamily = readings.filter { $0.family == reading.family }.count == 1
        let name = uniqueFamily ? reading.family : reading.label
        return VStack(alignment: .leading, spacing: 1) {
            Text(name)
                .font(.system(size: small ? 9 : 11, weight: .medium))
                .foregroundStyle(palette.textLabel)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(latest?.formattedValue(useMmol: snap.useMmol) ?? "–")
                    .font(.system(size: small ? (readings.count > 2 ? 17 : 22) : 26, weight: .semibold))
                    .foregroundStyle(stale ? palette.textDim : glanceColor(snap.valueColor(sgv: latest?.sgv ?? 0), palette: palette))
                    .minimumScaleFactor(0.7)
                if !stale, let latest {
                    Text(latest.arrow)
                        .font(.system(size: small ? 11 : 13, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                }
            }
            .lineLimit(1)
            Text(stale ? reading.statusLabel : reading.isPrimary == true ? "Primary" : " ")
                .font(.system(size: small ? 9 : 10, weight: .medium))
                .foregroundStyle(stale ? .orange : palette.textLabel)
                .lineLimit(1)
                .accessibilityHidden(!stale && reading.isPrimary != true)
        }
        .accessibilityElement(children: .combine)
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
            if let readings = snap.sensorReadings, !readings.isEmpty {
                MultiSensorGlance(readings: readings, entry: entry, palette: palette, small: true)
            } else if let latest = snap.latest {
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
                if latest.ageMinutes(at: entry.date) >= 10 {
                    Text("stale \(Int(latest.ageMinutes(at: entry.date)))m")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                }
            } else {
                Text("--")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(palette.textDim)
            }
            Spacer(minLength: 4)
            if snap.canShowPrimaryChart && (snap.sensorReadings?.count ?? 0) <= 2 {
                Sparkline(valuesMgdl: snap.sparkMgdl, useMmol: snap.useMmol, color: palette.line)
                    .frame(minHeight: snap.sensorReadings == nil ? 30 : 20)
            }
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
        if let readings = snap.sensorReadings, !readings.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                MultiSensorGlance(readings: readings, entry: entry, palette: palette)
                if snap.canShowPrimaryChart {
                    Sparkline(valuesMgdl: snap.sparkMgdl, useMmol: snap.useMmol, color: palette.line)
                } else {
                    Spacer()
                }
            }
            .padding(14)
        } else {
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
                        if latest.ageMinutes(at: entry.date) >= 10 {
                            Text("stale \(Int(latest.ageMinutes(at: entry.date)))m")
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
}

// MARK: Large — header + chart + KPI grid

struct GlucyLargeView: View {
    var entry: GlanceEntry
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = Palette.current(scheme)
        let snap = entry.snapshot
        VStack(alignment: .leading, spacing: 8) {
            if let readings = snap.sensorReadings, !readings.isEmpty {
                MultiSensorGlance(readings: readings, entry: entry, palette: palette)
            } else if let latest = snap.latest {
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
                    if latest.ageMinutes(at: entry.date) >= 10 {
                        Text("stale")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }
            }
            if snap.canShowPrimaryChart {
                Sparkline(valuesMgdl: snap.sparkMgdl, useMmol: snap.useMmol, color: palette.line)
                    .frame(minHeight: 90)
            } else {
                Spacer()
            }
            if snap.canShowPrimaryChart, let s = snap.stats {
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

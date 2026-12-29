import SwiftUI
import Charts

// MARK: - WorkbenchWindowView (32-day telemetry workbench)

enum WorkbenchMode: String, CaseIterable, Identifiable {
    case timeline = "Timeline"
    case agp = "AGP Modal Day"
    case compare = "Daily Overlay"
    var id: String { rawValue }
}

struct WorkbenchWindowView: View {
    @Environment(GlucoseStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var mode: WorkbenchMode = .timeline
    @State private var selectedHours: Double = 24
    @State private var agpDays: Double = 14
    @State private var anchorDate = Date()
    @State private var useAnchor = false
    @State private var isBackfilling = false

    private let presets: [(label: String, hours: Double)] = [
        ("6h", 6), ("12h", 12), ("24h", 24), ("3d", 72),
        ("7d", 168), ("14d", 336), ("30d", 720),
    ]

    var body: some View {
        let palette = Palette.current(colorScheme)
        VStack(spacing: 0) {
            toolbar(palette: palette)
            Divider()
            switch mode {
            case .timeline: timelineBody(palette: palette)
            case .agp: agpBody(palette: palette)
            case .compare: compareBody(palette: palette)
            }
        }
        .frame(minWidth: 1100, minHeight: 620)
        .frame(width: 1320, height: 720)
        .background(palette.background.opacity(0.4))
        .onAppear {
            NSApp.setActivationPolicy(.accessory)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: Toolbar

    private func toolbar(palette: Palette) -> some View {
        HStack(spacing: 12) {
            Picker("Mode", selection: $mode) {
                ForEach(WorkbenchMode.allCases) { m in Text(m.rawValue).tag(m) }
            }
            .pickerStyle(.segmented)
            .frame(width: 340)

            if mode == .timeline {
                HStack(spacing: 2) {
                    ForEach(presets, id: \.label) { p in
                        Button(p.label) { selectedHours = p.hours; useAnchor = false }
                            .buttonStyle(.plain)
                            .font(ThemeFont.mono(11, weight: p.hours == selectedHours ? .semibold : .regular))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Capsule().fill(p.hours == selectedHours ? palette.line.opacity(0.3) : palette.grid.opacity(0.15)))
                            .foregroundStyle(p.hours == selectedHours ? palette.textMain : palette.textDim)
                    }
                }
                DatePicker("", selection: $anchorDate, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                    .frame(width: 170)
                Toggle("Jump", isOn: $useAnchor)
                    .toggleStyle(.checkbox)
                    .font(ThemeFont.ui(11))
            }

            if mode == .agp {
                Picker("Period", selection: $agpDays) {
                    Text("14d").tag(14.0)
                    Text("30d").tag(30.0)
                }
                .pickerStyle(.segmented)
                .frame(width: 140)
            }

            Spacer()
            if isBackfilling { ProgressView().scaleEffect(0.6) }
            Button("Backfill 32d") {
                isBackfilling = true
                Task {
                    await store.fetchFullHistory()
                    isBackfilling = false
                }
            }
            .adaptiveGlassButton()
            .controlSize(.small)
            .disabled(isBackfilling)
            Text("\(store.entries.count) readings")
                .font(ThemeFont.mono(11))
                .foregroundStyle(palette.textLabel)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: Timeline

    private func timelineSlice() -> [GlucoseEntry] {
        let end = useAnchor ? anchorDate : Date()
        let start = end.addingTimeInterval(-selectedHours * 3600)
        return store.entries.filter { $0.timestamp >= start && $0.timestamp <= end }
    }

    private func timelineBody(palette: Palette) -> some View {
        let slice = timelineSlice()
        let sampled = Downsampler.chartSamples(slice, threshold: 900)
        let useMmol = store.config.useMmol
        let low = store.config.lowThreshold
        let high = store.config.highThreshold
        return VStack(spacing: 0) {
            kpiRibbon(entries: slice, palette: palette)
            Chart {
                ForEach(sampled) { sample in
                    let e = sample.entry
                    AreaMark(
                        x: .value("Time", e.timestamp),
                        yStart: .value("Floor", useMmol ? 2.2 : 2.2 * GlucoseEntry.mgdlToMmol),
                        yEnd: .value("Glucose", useMmol ? e.mmol : e.sgv),
                        series: .value("Segment", "area-\(sample.segmentStart)")
                    )
                    .foregroundStyle(palette.line.opacity(0.12).gradient)
                    .interpolationMethod(.catmullRom)
                }
                ForEach(sampled) { sample in
                    let e = sample.entry
                    LineMark(
                        x: .value("Time", e.timestamp),
                        y: .value("Glucose", useMmol ? e.mmol : e.sgv),
                        series: .value("Segment", "curve-\(sample.segmentStart)")
                    )
                    .foregroundStyle(palette.line)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                    .interpolationMethod(.catmullRom)
                }
                ForEach(sampled.filter(\.isolated)) { sample in
                    PointMark(x: .value("Time", sample.entry.timestamp),
                              y: .value("Glucose", sample.entry.displayValue(useMmol: useMmol)))
                        .foregroundStyle(palette.line)
                        .symbolSize(12)
                }
                RuleMark(y: .value("Low", useMmol ? low : low * GlucoseEntry.mgdlToMmol))
                    .foregroundStyle(palette.refLow.opacity(0.7))
                    .lineStyle(StrokeStyle(dash: [5, 4]))
                RuleMark(y: .value("High", useMmol ? high : high * GlucoseEntry.mgdlToMmol))
                    .foregroundStyle(palette.refHigh.opacity(0.7))
                    .lineStyle(StrokeStyle(dash: [5, 4]))
            }
            .chartScrollableAxes(.horizontal)
            .chartXVisibleDomain(length: visibleDomainLength)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 10)) { _ in
                    AxisGridLine().foregroundStyle(palette.grid.opacity(0.5))
                    AxisValueLabel(format: selectedHours <= 48 ? .dateTime.day().hour() : .dateTime.month().day(), centered: true)
                        .font(ThemeFont.mono(9)).foregroundStyle(palette.textLabel)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisGridLine().foregroundStyle(palette.grid.opacity(0.5))
                    AxisValueLabel().font(ThemeFont.mono(9)).foregroundStyle(palette.textLabel)
                }
            }
            .padding(14)
            .help("Scroll to pan X · Shift+Scroll to pan Y · Cmd+Scroll / pinch to zoom (1h–32d)")
            if slice.isEmpty {
                Text("No readings in this window")
                    .font(ThemeFont.ui(13)).foregroundStyle(palette.textDim)
                    .padding(.bottom, 16)
            }
        }
    }

    private var visibleDomainLength: TimeInterval {
        min(32 * 86400, max(3600, selectedHours * 3600))
    }

    private func kpiRibbon(entries: [GlucoseEntry], palette: Palette) -> some View {
        let s = StatsEngine.statsForSlice(
            label: "win", slice: entries,
            lowThreshold: store.config.lowThreshold, highThreshold: store.config.highThreshold
        )
        let stdTIR = StatsEngine.tir(lowThreshold: 3.9, highThreshold: 10.0, entries: entries)
        func kpi(_ title: String, _ value: String) -> some View {
            VStack(spacing: 1) {
                Text(title).font(ThemeFont.ui(9, weight: .medium)).foregroundStyle(palette.textLabel)
                Text(value).font(ThemeFont.mono(12, weight: .semibold)).foregroundStyle(palette.textMain)
            }
            .frame(minWidth: 90)
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 16) {
                kpi("Count", "\(s.count)")
                kpi("Mean", String(format: "%.1f", s.meanMmol))
                kpi("eA1C", String(format: "%.1f%%", s.eA1C))
                kpi("GMI", String(format: "%.1f%%", s.gmi))
                kpi("SD", String(format: "%.2f", s.stdDevMmol))
                kpi("CV%", String(format: "%.0f%%", s.cvPercent))
                kpi("TIR 3.4–8.9", String(format: "%.0f%%", s.tirInPercent))
                kpi("TIR 3.9–10", String(format: "%.0f%%", stdTIR.inRange))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .monospacedDigit()
        .background(palette.grid.opacity(0.10))
    }

    // MARK: AGP modal day

    private func agpBody(palette: Palette) -> some View {
        let cutoff = Date().addingTimeInterval(-agpDays * 86400)
        let cutoffMs = Int64(cutoff.timeIntervalSince1970 * 1000.0)
        let slice = store.entries.filter { $0.date >= cutoffMs }
        let buckets = AGPEngine.build(from: slice)
        let useMmol = store.config.useMmol
        func y(_ v: Double) -> Double { useMmol ? v : v * GlucoseEntry.mgdlToMmol }
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: Date())
        func refDate(minute: Int) -> Date { dayStart.addingTimeInterval(Double(minute) * 60.0) }
        return VStack(spacing: 4) {
            Text("Ambulatory Glucose Profile — last \(Int(agpDays))d · \(slice.count) readings · 96 × 15-min buckets")
                .font(ThemeFont.mono(11)).foregroundStyle(palette.textDim)
                .padding(.top, 8)
            Chart {
                ForEach(buckets) { b in
                    AreaMark(
                        x: .value("Time", refDate(minute: b.startMinute)),
                        yStart: .value("p10", y(b.p10)),
                        yEnd: .value("p90", y(b.p90))
                    )
                    .foregroundStyle(palette.line.opacity(0.12))
                    .interpolationMethod(.catmullRom)
                }
                ForEach(buckets) { b in
                    AreaMark(
                        x: .value("Time", refDate(minute: b.startMinute)),
                        yStart: .value("p25", y(b.p25)),
                        yEnd: .value("p75", y(b.p75))
                    )
                    .foregroundStyle(palette.line.opacity(0.28))
                    .interpolationMethod(.catmullRom)
                }
                ForEach(buckets) { b in
                    LineMark(
                        x: .value("Time", refDate(minute: b.startMinute)),
                        y: .value("p50", y(b.p50))
                    )
                    .foregroundStyle(palette.line)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                    .interpolationMethod(.catmullRom)
                }
                RuleMark(y: .value("Low", y(store.config.lowThreshold)))
                    .foregroundStyle(palette.refLow.opacity(0.7)).lineStyle(StrokeStyle(dash: [5, 4]))
                RuleMark(y: .value("High", y(store.config.highThreshold)))
                    .foregroundStyle(palette.refHigh.opacity(0.7)).lineStyle(StrokeStyle(dash: [5, 4]))
            }
            .chartXScale(domain: dayStart...dayStart.addingTimeInterval(86400))
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                    AxisGridLine().foregroundStyle(palette.grid.opacity(0.5))
                    AxisValueLabel(format: .dateTime.hour(), centered: true)
                        .font(ThemeFont.mono(9)).foregroundStyle(palette.textLabel)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisGridLine().foregroundStyle(palette.grid.opacity(0.5))
                    AxisValueLabel().font(ThemeFont.mono(9)).foregroundStyle(palette.textLabel)
                }
            }
            .padding(14)
            HStack(spacing: 16) {
                legendSwatch(palette.line.opacity(0.28), "25–75% IQR")
                legendSwatch(palette.line.opacity(0.12), "10–90% band")
                legendSwatch(palette.line, "Median")
            }
            .font(ThemeFont.ui(11)).foregroundStyle(palette.textDim)
            .padding(.bottom, 12)
        }
    }

    private func legendSwatch(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 18, height: 8)
            Text(label)
        }
    }
}

private struct WorkbenchPlotPoint: Identifiable {
    let id: String
    let time: Date
    let value: Double
    let series: String
}

extension WorkbenchWindowView {
    // MARK: Daily overlay comparison

    private func stridedToday(_ pts: [WorkbenchPlotPoint]) -> [WorkbenchPlotPoint] {
        guard pts.count > 900 else { return pts }
        let strideN = (pts.count + 899) / 900
        var out: [WorkbenchPlotPoint] = []
        out.reserveCapacity(901)
        var i = 0
        while i < pts.count {
            out.append(pts[i])
            i += strideN
        }
        if out.last?.id != pts.last?.id, let last = pts.last { out.append(last) }
        return out
    }

    private func compareBody(palette: Palette) -> some View {
        let useMmol = store.config.useMmol
        let cal = Calendar.current
        let now = Date()
        let dayStart = cal.startOfDay(for: now)
        let yesterdayStart = cal.date(byAdding: .day, value: -1, to: dayStart)!
        let weekAgoMs = Int64(now.addingTimeInterval(-7 * 86400).timeIntervalSince1970 * 1000.0)
        let entries = store.entries.filter { $0.date >= weekAgoMs }

        func refTime(_ d: Date) -> Date {
            let c = cal.dateComponents([.hour, .minute, .second], from: d)
            return cal.date(bySettingHour: c.hour ?? 0, minute: c.minute ?? 0, second: 0, of: dayStart) ?? dayStart
        }

        let todayPts: [WorkbenchPlotPoint] = entries
            .filter { cal.isDate($0.timestamp, inSameDayAs: now) }
            .map { e in WorkbenchPlotPoint(id: "t\(e.date)", time: refTime(e.timestamp), value: useMmol ? e.mmol : e.sgv, series: "Today") }
        let yestPts: [WorkbenchPlotPoint] = entries
            .filter { $0.timestamp >= yesterdayStart && $0.timestamp < dayStart }
            .map { e in WorkbenchPlotPoint(id: "y\(e.date)", time: refTime(e.timestamp), value: useMmol ? e.mmol : e.sgv, series: "Yesterday") }

        // 7-day rolling average per 15-min bucket of day.
        var bucketSums = Array(repeating: 0.0, count: 96)
        var bucketCounts = Array(repeating: 0, count: 96)
        for e in entries {
            let comps = cal.dateComponents([.hour, .minute], from: e.timestamp)
            let m = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            let idx = max(0, min(95, m / 15))
            bucketSums[idx] += (useMmol ? e.mmol : e.sgv)
            bucketCounts[idx] += 1
        }
        var avgPts: [WorkbenchPlotPoint] = []
        for i in 0..<96 where bucketCounts[i] > 0 {
            avgPts.append(WorkbenchPlotPoint(
                id: "a\(i)", time: dayStart.addingTimeInterval(Double(i * 15) * 60.0),
                value: bucketSums[i] / Double(bucketCounts[i]), series: "7-day avg"
            ))
        }

        return VStack(spacing: 4) {
            Text("Daily Overlay — 00:00–24:00 · Today vs Yesterday vs 7-day average")
                .font(ThemeFont.mono(11)).foregroundStyle(palette.textDim)
                .padding(.top, 8)
            Chart {
                ForEach(avgPts) { p in
                    LineMark(x: .value("Time", p.time), y: .value("Glucose", p.value), series: .value("Series", p.series))
                        .foregroundStyle(palette.textLabel.opacity(0.8))
                        .lineStyle(StrokeStyle(lineWidth: 1.4, dash: [6, 3]))
                        .interpolationMethod(.catmullRom)
                }
                ForEach(yestPts) { p in
                    LineMark(x: .value("Time", p.time), y: .value("Glucose", p.value), series: .value("Series", p.series))
                        .foregroundStyle(palette.line.opacity(0.55))
                        .lineStyle(StrokeStyle(lineWidth: 1.4))
                        .interpolationMethod(.catmullRom)
                }
                ForEach(stridedToday(todayPts)) { p in
                    LineMark(x: .value("Time", p.time), y: .value("Glucose", p.value), series: .value("Series", p.series))
                        .foregroundStyle(Color(hex: "#66D9EF"))
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        .interpolationMethod(.catmullRom)
                }
                RuleMark(y: .value("Low", useMmol ? store.config.lowThreshold : store.config.lowThreshold * GlucoseEntry.mgdlToMmol))
                    .foregroundStyle(palette.refLow.opacity(0.7)).lineStyle(StrokeStyle(dash: [5, 4]))
                RuleMark(y: .value("High", useMmol ? store.config.highThreshold : store.config.highThreshold * GlucoseEntry.mgdlToMmol))
                    .foregroundStyle(palette.refHigh.opacity(0.7)).lineStyle(StrokeStyle(dash: [5, 4]))
            }
            .chartXScale(domain: dayStart...dayStart.addingTimeInterval(86400))
            .chartForegroundStyleScale([
                "Today": Color(hex: "#66D9EF"),
                "Yesterday": palette.line.opacity(0.55),
                "7-day avg": palette.textLabel.opacity(0.8),
            ])
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                    AxisGridLine().foregroundStyle(palette.grid.opacity(0.5))
                    AxisValueLabel(format: .dateTime.hour(), centered: true)
                        .font(ThemeFont.mono(9)).foregroundStyle(palette.textLabel)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisGridLine().foregroundStyle(palette.grid.opacity(0.5))
                    AxisValueLabel().font(ThemeFont.mono(9)).foregroundStyle(palette.textLabel)
                }
            }
            .padding(14)
        }
    }
}

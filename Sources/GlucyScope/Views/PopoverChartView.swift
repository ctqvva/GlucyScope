import SwiftUI
import Charts
import AppKit
import Observation

// MARK: - PopoverZoomState (manual viewport for trackpad gestures)
//
// Pinch / ⌘-scroll zooms the time axis around the cursor, plain two-finger
// scroll pans, ⇧-scroll pans Y. A live viewport can keep a custom span.
// AppKit routes trackpad gestures through the chart's current window.

@Observable
final class PopoverZoomState {
    private var manualRange: ClosedRange<Date>?
    private var liveSpan: TimeInterval?
    var isFollowingLive: Bool { manualRange == nil }
    var xRange: ClosedRange<Date>? { range(following: autoRange) }

    func range(following liveRange: ClosedRange<Date>) -> ClosedRange<Date>? {
        if let manualRange { return manualRange }
        guard let liveSpan else { return nil }
        return liveRange.upperBound.addingTimeInterval(-liveSpan)...liveRange.upperBound
    }
    /// Vertical offset as a fraction of the Y span (±1 max). Fractional so
    /// no data-span state is needed to clamp it.
    var yShiftFrac: Double = 0
    // Gesture inputs mirror the rendered viewport, but must not invalidate it.
    // Observing a freshly computed autoRange here used to make each chart
    // render schedule another render, even when no readings had changed.
    @ObservationIgnored var hoverDate: Date?
    @ObservationIgnored private var autoRange: ClosedRange<Date> = Date()...Date()
    @ObservationIgnored private var dataFirst: Date = .distantPast
    @ObservationIgnored private var fullSpan: TimeInterval = 86400
    @ObservationIgnored private var futureBound: Date = .distantFuture
    @ObservationIgnored var plotSize: CGSize = .zero

    func reset() {
        manualRange = nil
        liveSpan = nil
        yShiftFrac = 0
    }

    func returnToLive() {
        guard let manualRange else { return }
        liveSpan = manualRange.upperBound.timeIntervalSince(manualRange.lowerBound)
        self.manualRange = nil
    }

    func snapshot(auto: ClosedRange<Date>, fullFirst: Date, fullLast: Date, futureBound: Date) {
        autoRange = auto
        dataFirst = fullFirst
        self.futureBound = futureBound
        fullSpan = max(3600, fullLast.timeIntervalSince(fullFirst))
    }

    var pxPerSec: Double {
        let r = xRange ?? autoRange
        let len = r.upperBound.timeIntervalSince(r.lowerBound)
        guard plotSize.width > 0, len > 0 else { return 1 }
        return Double(plotSize.width) / len
    }

    func unitsPerPx(span: Double) -> Double {
        guard plotSize.height > 0, span > 0 else { return 0.01 }
        return span / Double(plotSize.height)
    }

    /// Vertical pan as a fraction of plot height (fraction of Y span).
    func panY(byFraction f: Double) {
        guard f.isFinite, f != 0 else { return }
        yShiftFrac = min(1, max(-1, yShiftFrac + f))
    }

    private func clamped(_ start: Date, length: TimeInterval) -> ClosedRange<Date> {
        // May roam the full retained history (past the horizon pills), but
        // never past the prediction line end (plus a 2-minute pad).
        let lo = dataFirst.addingTimeInterval(-length)
        let hi = max(lo, futureBound.addingTimeInterval(120 - length))
        let s = min(max(start, lo), hi)
        return s...(s + length)
    }

    func zoom(by factor: Double, around anchor: Date?) {
        guard factor.isFinite, factor > 0 else { return }
        let base = xRange ?? autoRange
        let len = max(60, base.upperBound.timeIntervalSince(base.lowerBound))
        // Zoom-out may grow past the horizon pills up to the full history.
        // The window stays manual once touched; double-click returns to follow.
        let newLen = min(fullSpan, max(300, len / factor))
        let a = anchor ?? base.lowerBound.addingTimeInterval(len / 2)
        let f = min(1, max(0, a.timeIntervalSince(base.lowerBound) / len))
        manualRange = clamped(a.addingTimeInterval(-f * newLen), length: newLen)
    }

    func panX(bySeconds s: Double) {
        guard s.isFinite, s != 0 else { return }
        let base = xRange ?? autoRange
        let len = max(60, base.upperBound.timeIntervalSince(base.lowerBound))
        manualRange = clamped(base.lowerBound.addingTimeInterval(s), length: len)
    }
}

// MARK: - PopoverChartView (interactive curve + horizon pills + forecast + ruler)

struct PopoverChartView: View {
    @Environment(GlucoseStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme

    @State private var mirror = MirrorController.shared
    @State private var hoverDate: Date?
    @State private var dragStart: Date?
    @State private var dragEnd: Date?
    @State private var isDragging = false
    @State private var zoom = PopoverZoomState()

    private let horizons: [Double] = [1, 3, 6, 12, 24]

    var body: some View {
        let palette = Palette.current(colorScheme)
        let useMmol = store.config.useMmol
        let low = store.config.lowThreshold
        let high = store.config.highThreshold
        let history = mirror.historySensor
        let visible = history == nil ? store.entries : (mirror.historyTrace?.entries ?? [])
        let peers = history == nil && store.activeSource == .mirror
            ? mirror.sensorSelection.comparisonTraces(in: mirror.liveTraces, primaryID: mirror.selectedSensor?.id) : []
        let forecast: [ForecastPoint] = history == nil ? store.forecast : []
        let now = Date()
        let showForecast: Bool = {
            guard !forecast.isEmpty, let latest = store.latestEntry else { return false }
            return now.timeIntervalSince(latest.timestamp) < 10 * 60
        }()

        let visibleForecast = showForecast ? forecast : []
        let viewport = chartViewport(
            visible: visible, peers: peers, forecast: visibleForecast,
            anchor: history == nil ? now : (visible.last?.timestamp ?? now)
        )
        let effectiveXDomain = zoom.range(following: viewport.auto) ?? viewport.auto

        let cursor = (!isDragging ? hoverDate : nil).flatMap {
            ChartCursor(date: $0, primary: visible, peers: peers, domain: effectiveXDomain)
        }

        VStack(spacing: 0) {
            topBar(palette: palette, history: history)
            if let history {
                HStack {
                    Label("Chart history: \(mirror.sensorDisplayName(history))", systemImage: "clock")
                    Spacer()
                    Text(visible.isEmpty ? "No readings" : "Readings and stats stay live")
                }
                .font(ThemeFont.mono(10))
                .foregroundStyle(palette.textDim)
                .padding(.bottom, 4)
            } else if !peers.isEmpty {
                comparisonLegend(peers: peers, palette: palette)
            }
            ZStack(alignment: .top) {
                chartBody(
                    palette: palette, useMmol: useMmol, low: low, high: high,
                    visible: visible, peers: peers, isHistory: history != nil,
                    forecast: visibleForecast, effectiveXDomain: effectiveXDomain, cursor: cursor
                )
                readoutPill(palette: palette, visible: visible, domain: effectiveXDomain, cursor: cursor)
                    .padding(.top, 2)
            }
            .monospacedDigit()
        }
        .padding(8)
        .onChange(of: viewport, initial: true) {
            zoom.snapshot(auto: viewport.auto, fullFirst: viewport.fullFirst,
                          fullLast: viewport.fullLast, futureBound: viewport.futureBound)
        }
        .onChange(of: mirror.historySensorName) {
            zoom.reset()
            hoverDate = nil
            isDragging = false
        }
        // Keyboard zoom (panel-key permitting): guaranteed non-gesture path.
        .onKeyPress("+") { zoom.zoom(by: 1.5, around: zoom.hoverDate); return .handled }
        .onKeyPress("=") { zoom.zoom(by: 1.5, around: zoom.hoverDate); return .handled }
        .onKeyPress("-") { zoom.zoom(by: 1 / 1.5, around: zoom.hoverDate); return .handled }
        .onKeyPress("0") { zoom.reset(); return .handled }
    }

    // MARK: Top overlay bar

    private func topBar(palette: Palette, history: MirrorSensor?) -> some View {
        HStack(spacing: 4) {
            ForEach(horizons, id: \.self) { h in
                Button(h == 24 ? "24h" : "\(Int(h))h") {
                    store.horizonHours = h
                    zoom.reset()
                }
                .buttonStyle(.plain)
                .font(ThemeFont.mono(10, weight: h == store.horizonHours ? .semibold : .regular))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(h == store.horizonHours ? palette.line.opacity(0.28) : palette.grid.opacity(0.18))
                )
                .foregroundStyle(h == store.horizonHours ? palette.textMain : palette.textDim)
                .onHover { _ in }
                .help("Show last \(Int(h)) hour\(Int(h) == 1 ? "" : "s")")
            }
            Spacer()
            // Fallback zoom (trackpad-less mice): steps around the cursor.
            Button { zoom.zoom(by: 1.5, around: zoom.hoverDate) } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .buttonStyle(.plain)
            .font(ThemeFont.mono(10, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Capsule().fill(palette.grid.opacity(0.18)))
            .foregroundStyle(palette.textDim)
            .help("Zoom in")
            Button { zoom.zoom(by: 1 / 1.5, around: zoom.hoverDate) } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .buttonStyle(.plain)
            .font(ThemeFont.mono(10, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Capsule().fill(palette.grid.opacity(0.18)))
            .foregroundStyle(palette.textDim)
            .help("Zoom out")
            if history != nil {
                Button("Back to live") { mirror.returnToLiveChart() }
                    .buttonStyle(.plain)
                    .font(ThemeFont.mono(10, weight: .semibold))
                    .foregroundStyle(palette.textMain)
                    .padding(.horizontal, 4)
            }
            // Explicit way back: appears whenever the viewport left live
            // follow (pinch / pan), so explorations never strand the chart.
            if !zoom.isFollowingLive || (history != nil && zoom.yShiftFrac != 0) {
                Button {
                    if history == nil { zoom.returnToLive() }
                    else { zoom.reset() }
                } label: {
                    Label(history == nil ? "Live" : "Reset", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .font(ThemeFont.mono(10, weight: .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(palette.line.opacity(0.28)))
                .foregroundStyle(palette.textMain)
                .help(history == nil ? "Follow latest readings at this zoom" : "Reset history view")
            }
        }
        .padding(.bottom, 4)
    }

    private func readoutPill(
        palette: Palette, visible: [GlucoseEntry], domain: ClosedRange<Date>, cursor: ChartCursor?
    ) -> some View {
        let range = rangeReadout(visible: visible, domain: domain)
        return Group {
            if let text = range {
                Text(text)
            } else if let cursor {
                HStack(spacing: 6) {
                    Text(cursor.timestamp.formatted(.verbatim("\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", timeZone: .current, calendar: .current)))
                    ForEach(cursor.samples) { sample in
                        Text(cursorLabel(sample))
                            .foregroundStyle(sample.id.map { Self.comparisonColor(id: $0, scheme: colorScheme) }
                                             ?? palette.textMain)
                    }
                }
            }
        }
        .font(ThemeFont.mono(10, weight: .medium))
        .foregroundStyle(palette.textMain)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .glassCapsule(stroke: palette.grid)
        .opacity(cursor != nil || range != nil ? 1 : 0)
        .allowsHitTesting(false)
    }

    private func cursorLabel(_ sample: ChartCursor.Sample) -> String {
        let useMmol = store.config.useMmol
        let m = sample.metrics
        let value = sample.entry.formattedValue(useMmol: useMmol)
        let d5 = useMmol ? m.delta5mMmol : m.delta5mMmol * GlucoseEntry.mgdlToMmol
        let delta = useMmol ? String(format: "%+.1f", d5) : String(format: "%+.0f", d5)
        return "\(value) \(m.trendArrow) · \(delta) (5m)"
    }

    private func rangeReadout(visible: [GlucoseEntry], domain: ClosedRange<Date>) -> String? {
        // Use the range shown in this render, not the last gesture snapshot.
        if isDragging, let a = dragStart, let b = dragEnd {
            let inView = visible.filter { domain.contains($0.timestamp) }
            let pool = inView.isEmpty ? visible : inView
            let start = min(a, b), end = max(a, b)
            let slice = pool.filter { $0.timestamp >= start && $0.timestamp <= end }
            guard !slice.isEmpty else { return nil }
            let useMmol = store.config.useMmol
            let vals = slice.map(\.mmol)
            let lo = vals.min() ?? 0, hi = vals.max() ?? 0
            let mean = vals.reduce(0, +) / Double(vals.count)
            let delta = (slice.last?.mmol ?? 0) - (slice.first?.mmol ?? 0)
            let mins = max(1, Int(end.timeIntervalSince(start) / 60))
            let dur = mins >= 60 ? String(format: "%dh %02dm", mins / 60, mins % 60) : "\(mins)m"
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            func fmt(_ v: Double) -> String {
                useMmol ? String(format: "%.1f", v) : String(format: "%.0f", v * GlucoseEntry.mgdlToMmol)
            }
            return "\(f.string(from: start)) → \(f.string(from: end)) (\(dur))  ·  Δ \(fmt(delta))  ·  Min \(fmt(lo)) / Max \(fmt(hi))  ·  Mean \(fmt(mean))"
        }
        return nil
    }

    // MARK: Chart

    private struct ChartViewport: Equatable {
        let auto: ClosedRange<Date>
        let fullFirst: Date
        let fullLast: Date
        let futureBound: Date
    }

    private func chartViewport(
        visible: [GlucoseEntry], peers: [MirrorTrace], forecast: [ForecastPoint], anchor: Date
    ) -> ChartViewport {
        // Auto-follow opens on the horizon, but gestures may roam full history.
        let horizonCutoff = anchor.addingTimeInterval(-store.horizonHours * 3600)
        let bounds = peers.flatMap { [$0.entries.first?.timestamp, $0.entries.last?.timestamp].compactMap { $0 } }
        let autoEntries = visible.filter { $0.timestamp >= horizonCutoff }
        let xDomain: ClosedRange<Date> = {
            let base = autoEntries.isEmpty ? visible : autoEntries
            guard let first = base.first?.timestamp, let last = base.last?.timestamp else {
                return anchor.addingTimeInterval(-24 * 3600)...anchor
            }
            let start = max(horizonCutoff, min(first, bounds.min() ?? first))
            let newest = max(last, bounds.max() ?? last)
            let end = forecast.last?.date ?? newest
            let paddedEnd = max(end, newest.addingTimeInterval(store.horizonHours * 3600 * 0.02))
            return min(start, first)...paddedEnd
        }()
        let fullFirst = ([visible.first?.timestamp, bounds.min()].compactMap { $0 }).min() ?? xDomain.lowerBound
        let fullLast = ([visible.last?.timestamp, bounds.max()].compactMap { $0 }).max() ?? xDomain.upperBound
        return ChartViewport(auto: xDomain, fullFirst: fullFirst, fullLast: fullLast,
                             futureBound: max(fullLast, forecast.last?.date ?? fullLast))
    }

    private func chartBody(
        palette: Palette, useMmol: Bool, low: Double, high: Double,
        visible: [GlucoseEntry], peers: [MirrorTrace], isHistory: Bool, forecast: [ForecastPoint],
        effectiveXDomain: ClosedRange<Date>, cursor: ChartCursor?
    ) -> some View {
        func yValue(_ e: GlucoseEntry) -> Double { useMmol ? e.mmol : e.sgv }
        func yForecast(_ p: ForecastPoint) -> Double { useMmol ? p.valueMmol : p.valueMmol * GlucoseEntry.mgdlToMmol }
        let yFloor: Double = useMmol ? 2.2 : 2.2 * GlucoseEntry.mgdlToMmol
        let inView: [GlucoseEntry] = {
            let pool = visible.filter { effectiveXDomain.contains($0.timestamp) }
            return pool.isEmpty ? visible : pool
        }()
        let sampled = Downsampler.chartSamples(inView, threshold: 360)
        let comparisons = peers.map { trace in
            let pool = trace.entries.filter { effectiveXDomain.contains($0.timestamp) }
            return ComparisonPlot(id: trace.id, segments: Downsampler.contiguousSegments(pool).filter { $0.count > 1 },
                                  color: Self.comparisonColor(id: trace.id, scheme: colorScheme))
        }
        // NOTE: yTop must be computed in DISPLAY units. It was previously
        // computed in mmol unconditionally, so in mg/dL mode the domain came
        // out as 39.6...12 (upper < lower) and Swift Charts crashed when the
        // popover opened. Guard the ordering defensively.
        let yTop: Double = {
            let mx = (inView.map(yValue) + comparisons.flatMap { $0.segments.flatMap { $0.map(yValue) } }).max() ?? (useMmol ? 10 : 10 * GlucoseEntry.mgdlToMmol)
            // Forecast ceiling includes the cone top, in display units.
            let fm: Double = forecast.map { p in
                yForecast(p) + ForecastCone.halfWidth(offsetMinutes: p.offsetMinutes, useMmol: useMmol)
            }.max() ?? .leastNormalMagnitude
            let span = useMmol ? 1.5 : 1.5 * GlucoseEntry.mgdlToMmol
            let floor2 = useMmol ? 12.0 : 12.0 * GlucoseEntry.mgdlToMmol
            let top = max(floor2, mx + span, fm + span / 1.5)
            return max(top, yFloor + (useMmol ? 5.0 : 90.0))
        }()
        let yLow: Double = useMmol ? low : low * GlucoseEntry.mgdlToMmol
        let yHigh: Double = useMmol ? high : high * GlucoseEntry.mgdlToMmol

        let minEntry = inView.min(by: { $0.sgv < $1.sgv })
        let maxEntry = inView.max(by: { $0.sgv < $1.sgv })

        // Forecast tail: anchor ("now") + 6 forecast samples with cone
        // half-widths and stepped dash alphas. Built here (not inside the
        // Chart builder, which forbids control-flow statements).
        let tail: [(date: Date, value: Double, hw: Double, alpha: Double)] = {
            guard !forecast.isEmpty, let latest = visible.last else { return [] }
            var pts: [(date: Date, value: Double, hw: Double, alpha: Double)] = [
                (latest.timestamp, yValue(latest), ForecastCone.anchorHalfWidth(useMmol: useMmol), 0.62)
            ]
            let alphas = [0.55, 0.47, 0.38, 0.28, 0.18, 0.10]
            for (i, p) in forecast.enumerated() {
                pts.append((
                    date: p.date,
                    value: yForecast(p),
                    hw: ForecastCone.halfWidth(offsetMinutes: p.offsetMinutes, useMmol: useMmol),
                    alpha: alphas[min(i, alphas.count - 1)]
                ))
            }
            return pts
        }()

        return Chart {
            // Area fill
            ForEach(sampled) { sample in
                let e = sample.entry
                AreaMark(
                    x: .value("Time", e.timestamp),
                    yStart: .value("Floor", yFloor),
                    yEnd: .value("Glucose", yValue(e)),
                    series: .value("Kind", "area-\(sample.segmentStart)")
                )
                .foregroundStyle(
                    LinearGradient(
                        colors: [palette.line.opacity(0.18), palette.line.opacity(0.02)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
                .interpolationMethod(.catmullRom)
            }
            comparisonMarks(comparisons, useMmol: useMmol)
            // Main curve with threshold-aware vertical gradient
            ForEach(sampled) { sample in
                let e = sample.entry
                LineMark(
                    x: .value("Time", e.timestamp),
                    y: .value("Glucose", yValue(e)),
                    series: .value("Kind", "curve-\(sample.segmentStart)")
                )
                .foregroundStyle(
                    LinearGradient(
                        stops: [
                            .init(color: palette.low, location: 0.0),
                            .init(color: palette.line, location: 0.35),
                            .init(color: palette.line, location: 0.72),
                            .init(color: palette.high, location: 1.0),
                        ],
                        startPoint: .bottom, endPoint: .top
                    )
                )
                .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                .interpolationMethod(.catmullRom)
            }
            ForEach(sampled.filter(\.isolated)) { sample in
                PointMark(x: .value("Time", sample.entry.timestamp),
                          y: .value("Glucose", sample.entry.displayValue(useMmol: useMmol)))
                    .foregroundStyle(palette.line)
                    .symbolSize(12)
            }
            // Forecast: thin muted "- - - - -" tail like the phone dashboard.
            // A neutral wash (not cyan) keeps it clearly apart from the solid
            // measured curve; the center dash dissolves along the tail and no
            // "now" dot competes with the reading.
            if !tail.isEmpty {
                ForEach(tail.indices, id: \.self) { i in
                    AreaMark(
                        x: .value("Time", tail[i].date),
                        yStart: .value("Cone lo", tail[i].value - tail[i].hw),
                        yEnd: .value("Cone hi", tail[i].value + tail[i].hw),
                        series: .value("Kind", "Cone")
                    )
                    .foregroundStyle(palette.textDim.opacity(ForecastCone.fillAlpha))
                    .interpolationMethod(.catmullRom)
                }
                ForEach(tail.indices, id: \.self) { i in
                    LineMark(
                        x: .value("Time", tail[i].date),
                        y: .value("Forecast", tail[i].value),
                        series: .value("Kind", "Forecast")
                    )
                    .foregroundStyle(palette.textDim.opacity(tail[i].alpha))
                    .lineStyle(StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round, dash: [7, 5]))
                    .interpolationMethod(.catmullRom)
                }
            }
            // Reference range rules
            RuleMark(y: .value("Low", yLow))
                .foregroundStyle(palette.refLow.opacity(0.7))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 4]))
            RuleMark(y: .value("High", yHigh))
                .foregroundStyle(palette.refHigh.opacity(0.7))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 4]))
            // Min / max callout pins (exact extrema, guaranteed by Downsampler)
            if let mn = minEntry {
                PointMark(x: .value("Time", mn.timestamp), y: .value("Glucose", yValue(mn)))
                    .foregroundStyle(palette.refLow)
                    .symbol(.circle)
                    .symbolSize(36)
                    .annotation(position: .bottom, alignment: .center) {
                        Text(mn.formattedValue(useMmol: useMmol))
                            .font(ThemeFont.mono(10.5, weight: .medium))
                            .foregroundStyle(palette.textDim)
                    }
            }
            if let mx = maxEntry, mx.id != minEntry?.id {
                PointMark(x: .value("Time", mx.timestamp), y: .value("Glucose", yValue(mx)))
                    .foregroundStyle(palette.refLow)
                    .symbol(.circle)
                    .symbolSize(36)
                    .annotation(position: .top, alignment: .center) {
                        Text(mx.formattedValue(useMmol: useMmol))
                            .font(ThemeFont.mono(10.5, weight: .medium))
                            .foregroundStyle(palette.textDim)
                    }
            }
            // Highlighted reading from the stream hover
            if !isHistory, let hid = store.highlightedEntryID,
               let h = visible.first(where: { $0.id == hid }) {
                PointMark(x: .value("Time", h.timestamp), y: .value("Glucose", yValue(h)))
                    .foregroundStyle(.white)
                    .symbol(.circle)
                    .symbolSize(60)
                PointMark(x: .value("Time", h.timestamp), y: .value("Glucose", yValue(h)))
                    .foregroundStyle(palette.line)
                    .symbol(.circle)
                    .symbolSize(30)
            }
            // Hover cursor (scoped to the on-screen window while zoomed)
            if let cursor {
                RuleMark(x: .value("Cursor", cursor.timestamp))
                    .foregroundStyle(palette.textLabel.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                ForEach(cursor.samples) { sample in
                    PointMark(x: .value("Time", sample.entry.timestamp), y: .value("Glucose", yValue(sample.entry)))
                        .foregroundStyle(sample.id.map { Self.comparisonColor(id: $0, scheme: colorScheme) } ?? palette.line)
                        .symbol(.circle)
                        .symbolSize(sample.id == nil ? 40 : 30)
                }
            }
        }
        .chartXScale(domain: effectiveXDomain)
        .chartYScale(domain: {
            let span = yTop - yFloor
            let shift = zoom.yShiftFrac * span
            return (yFloor + shift)...(yTop + shift)
        }())
        .help("Hover: inspect · drag: range · scroll: pan · ⇧scroll: pan Y · ⌘scroll / pinch: zoom · double-click: reset")
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 6)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                    .foregroundStyle(palette.grid.opacity(0.6))
                AxisValueLabel(format: .dateTime.hour().minute(), centered: true)
                    .font(ThemeFont.mono(9))
                    .foregroundStyle(palette.textLabel)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 5)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                    .foregroundStyle(palette.grid.opacity(0.6))
                AxisValueLabel()
                    .font(ThemeFont.mono(9))
                    .foregroundStyle(palette.textLabel)
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    // True hover scrubbing: track the pointer everywhere on
                    // the plot and drive the magnetic readout from it — no
                    // click or press required. (Previously this relied on
                    // chartXSelection, which only responded near fresh data.)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard !isDragging else { return }
                            let d = date(at: location, proxy: proxy, geo: geo)
                            hoverDate = d
                            zoom.hoverDate = d
                        case .ended:
                            zoom.hoverDate = nil
                            if !isDragging { hoverDate = nil }
                        @unknown default:
                            break
                        }
                    }
                    .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                        zoom.plotSize = size
                    }
                    .gesture(
                        DragGesture(minimumDistance: 5)
                            .onChanged { v in
                                guard let plotFrame = proxy.plotFrame else { return }
                                let origin = geo[plotFrame].origin
                                let toDate: (CGFloat) -> Date? = { x in
                                    proxy.value(atX: x - origin.x, as: Date.self)
                                }
                                if !isDragging {
                                    isDragging = true
                                    hoverDate = nil
                                    dragStart = toDate(v.startLocation.x)
                                }
                                dragEnd = toDate(v.location.x)
                            }
                            .onEnded { _ in
                                // Keep the range readout briefly, then release.
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                                    isDragging = false
                                    dragStart = nil
                                    dragEnd = nil
                                }
                            }
                    )
                    .onTapGesture(count: 1) {
                        isDragging = false
                        dragStart = nil
                        dragEnd = nil
                    }
                    .onTapGesture(count: 2) {
                        zoom.reset()
                    }
            }
        }
        .background(ChartTrackpadSurface(zoom: zoom).allowsHitTesting(false))
    }

    private struct ComparisonPlot: Identifiable {
        let id: String
        let segments: [[GlucoseEntry]]
        let color: Color
    }

    static func comparisonColor(id: String, scheme: ColorScheme) -> Color {
        // Stable across launches and across sensors entering/leaving the chart.
        let hash = id.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        let tones = scheme == .dark ? ["#A5A3D9", "#C39AAE", "#9CB68A"] : ["#706CA6", "#9A637D", "#627E52"]
        return Color(hex: tones[Int(hash % UInt64(tones.count))])
    }

    private func comparisonLegend(peers: [MirrorTrace], palette: Palette) -> some View {
        HStack(spacing: 10) {
            if let sensor = mirror.selectedSensor {
                legendItem(name: mirror.sensorDisplayName(sensor), color: palette.line, lineWidth: 1.8)
                    .accessibilityLabel("Live source: \(mirror.sensorDisplayName(sensor))")
                    .help("Live source: \(mirror.sensorLabel(sensor))")
            }
            ForEach(peers) { peer in
                legendItem(name: mirror.sensorDisplayName(peer.sensor), color: Self.comparisonColor(id: peer.id, scheme: colorScheme), lineWidth: 1.25)
                    .accessibilityLabel("Comparison: \(mirror.sensorDisplayName(peer.sensor))")
                    .help("Comparison only: \(mirror.sensorLabel(peer.sensor))")
            }
            Spacer(minLength: 0)
        }
        .font(ThemeFont.mono(10))
        .lineLimit(1)
        .padding(.bottom, 4)
    }

    private func legendItem(name: String, color: Color, lineWidth: CGFloat) -> some View {
        HStack(spacing: 4) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 1))
                path.addLine(to: CGPoint(x: 17, y: 1))
            }
            .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .frame(width: 17, height: 2)
            Text(name)
        }
        .foregroundStyle(color)
    }

    @ChartContentBuilder
    private func comparisonMarks(_ comparisons: [ComparisonPlot], useMmol: Bool) -> some ChartContent {
        ForEach(comparisons) { comparison in
            ForEach(comparison.segments.indices, id: \.self) { segment in
                ForEach(Downsampler.lttb(comparison.segments[segment], threshold: 180)) { entry in
                    LineMark(x: .value("Time", entry.timestamp),
                             y: .value("Comparison glucose", entry.displayValue(useMmol: useMmol)),
                             series: .value("Sensor trace", "peer-\(comparison.id)-\(segment)"))
                        .foregroundStyle(comparison.color)
                        .lineStyle(StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.linear)
                }
            }
        }
    }

    /// Hover location → chart date via the plot frame.
    private func date(at location: CGPoint, proxy: ChartProxy, geo: GeometryProxy) -> Date? {
        guard let plotFrame = proxy.plotFrame else { return nil }
        let origin = geo[plotFrame].origin
        return proxy.value(atX: location.x - origin.x, as: Date.self)
    }
}


// MenuBarExtra can keep the SwiftUI view alive while closing its window.
// Bind the monitor to the actual NSWindow, not SwiftUI onAppear/onDisappear.
private struct ChartTrackpadSurface: NSViewRepresentable {
    let zoom: PopoverZoomState

    func makeNSView(context: Context) -> TrackpadView {
        let view = TrackpadView()
        view.zoom = zoom
        return view
    }

    func updateNSView(_ view: TrackpadView, context: Context) { view.zoom = zoom }

    static func dismantleNSView(_ view: TrackpadView, coordinator: ()) { view.detach() }

    final class TrackpadView: NSView {
        var zoom: PopoverZoomState?
        private var monitor: Any?
        private var wasVisible = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(windowVisibilityChanged(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                guard let self else { return event }
                return self.route(event)
            }
            visibilityChanged()
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            wasVisible = false
            zoom?.hoverDate = nil
        }

        @objc private func windowVisibilityChanged(_ notification: Notification) {
            visibilityChanged()
        }

        private func visibilityChanged() {
            guard let window else { return }
            let visible = window.isVisible && window.occlusionState.contains(.visible)
            guard wasVisible != visible else { return }
            wasVisible = visible
            if zoom?.hoverDate != nil { zoom?.hoverDate = nil }
        }

        private func route(_ event: NSEvent) -> NSEvent? {
            guard let window, window.isVisible,
                  (event.window ?? NSApp.keyWindow) === window, let zoom else { return event }
            let point = event.window == nil ? window.convertPoint(fromScreen: event.locationInWindow) : event.locationInWindow
            let overChart = bounds.contains(convert(point, from: nil))
            if event.type == .magnify {
                zoom.zoom(by: 1 + Double(event.magnification), around: overChart ? zoom.hoverDate : nil)
                return nil
            }
            guard overChart else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.contains(.command) {
                let step = event.hasPreciseScrollingDeltas
                    ? Double(event.scrollingDeltaY) * 0.01
                    : (event.scrollingDeltaY > 0 ? 0.3 : -0.3)
                zoom.zoom(by: 1 + step, around: zoom.hoverDate)
            } else if flags.contains(.shift) {
                let h = max(1, Double(zoom.plotSize.height))
                zoom.panY(byFraction: -Double(event.scrollingDeltaY) / h)
            } else {
                let dx = event.scrollingDeltaX != 0 ? event.scrollingDeltaX : event.scrollingDeltaY
                zoom.panX(bySeconds: -Double(dx) / zoom.pxPerSec)
            }
            return nil
        }
    }
}


/// Snap to actual in-window samples; omit comparison values too far from the cursor.
struct ChartCursor {
    struct Sample: Identifiable {
        let id: String?
        let entry: GlucoseEntry
        let metrics: VelocityMetrics
    }

    let timestamp: Date
    let samples: [Sample]

    init?(date: Date, primary: [GlucoseEntry], peers: [MirrorTrace], domain: ClosedRange<Date>) {
        let main = Self.sample(in: primary, near: date, id: nil, domain: domain)
        let anchor = main?.entry.timestamp ?? date
        var readings = main.map { [$0] } ?? []
        // Half a five-minute sample interval still pairs sensors on different clocks.
        let comparisonTolerance: TimeInterval = 2.5 * 60
        for trace in peers {
            if let sample = Self.sample(in: trace.entries, near: anchor, id: trace.id, domain: domain),
               abs(sample.entry.timestamp.timeIntervalSince(anchor)) <= comparisonTolerance {
                readings.append(sample)
            }
        }
        guard let first = readings.first else { return nil }
        timestamp = first.entry.timestamp
        samples = readings
    }

    private static func sample(
        in entries: [GlucoseEntry], near date: Date, id: String?, domain: ClosedRange<Date>
    ) -> Sample? {
        // Entries are time-sorted. Only the two neighbors can be closest.
        var lower = 0, upper = entries.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if entries[middle].timestamp < date { lower = middle + 1 }
            else { upper = middle }
        }
        let candidates = [lower - 1, lower].filter {
            entries.indices.contains($0) && domain.contains(entries[$0].timestamp)
        }
        guard let i = candidates.min(by: {
            abs(entries[$0].timestamp.timeIntervalSince(date)) < abs(entries[$1].timestamp.timeIntervalSince(date))
        }) else { return nil }
        return Sample(id: id, entry: entries[i], metrics: VelocityMetrics.metrics(for: entries, at: i))
    }
}

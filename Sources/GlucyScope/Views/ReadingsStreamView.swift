import SwiftUI

// MARK: - ReadingsStreamView (1m/5m list + TIR ribbon + cycleable stats footer)

struct ReadingsStreamView: View {
    @Environment(GlucoseStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme

    @State private var statsPage = 0
    @State private var hoveredID: Int64?

    var body: some View {
        let palette = Palette.current(colorScheme)
        VStack(spacing: 0) {
            headerControl(palette: palette)
            streamList(palette: palette)
            tirRibbon(palette: palette)
            statsFooter(palette: palette)
        }
        .monospacedDigit()
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    // MARK: Header (1m | 5m)

    private func headerControl(palette: Palette) -> some View {
        HStack {
            Spacer()
            HStack(spacing: 0) {
                modeButton("1m", active: !store.streamMode5m, palette: palette) {
                    store.streamMode5m = false
                }
                modeButton("5m", active: store.streamMode5m, palette: palette) {
                    store.streamMode5m = true
                }
            }
            .background(Capsule().fill(palette.grid.opacity(0.18)))
            .help(store.streamMode5m ? "5-minute steps — 10 rows ≈ 45 minutes" : "Every reading (1-minute cadence)")
        }
        .padding(.bottom, 4)
    }

    private func modeButton(_ title: String, active: Bool, palette: Palette, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(ThemeFont.mono(10, weight: active ? .semibold : .regular))
            .foregroundStyle(active ? palette.textMain : palette.textDim)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(active ? palette.line.opacity(0.30) : Color.clear))
    }

    // MARK: Rows

    private var displayRows: [(entry: GlucoseEntry, metrics: VelocityMetrics)] {
        let desc = store.entries.reversed() as [GlucoseEntry]
        guard !desc.isEmpty else { return [] }
        let filtered: [GlucoseEntry]
        if store.streamMode5m {
            var out: [GlucoseEntry] = []
            var lastKept: GlucoseEntry?
            for e in desc {
                if let l = lastKept {
                    let gapMin = Double(l.date - e.date) / 60000.0
                    if gapMin >= 4.5 { out.append(e); lastKept = e }
                } else {
                    out.append(e); lastKept = e
                }
                if out.count >= 60 { break }
            }
            filtered = out
        } else {
            filtered = Array(desc.prefix(60))
        }
        return filtered.map { e in (e, store.metrics(at: e)) }
    }

    private func streamList(palette: Palette) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 1) {
                ForEach(Array(displayRows.enumerated()), id: \.element.entry.id) { idx, row in
                    rowView(index: idx, entry: row.entry, metrics: row.metrics, palette: palette)
                }
            }
        }
        .frame(height: 215)
    }

    private func timestampLabel(index: Int, rows: [(entry: GlucoseEntry, metrics: VelocityMetrics)]) -> (String, Bool) {
        let entry = rows[index].entry
        let cal = Calendar.current
        let isFirst = index == 0
        if isFirst { return (Self.hourMinute(entry.timestamp), true) }
        let prev = rows[index - 1].entry.timestamp
        let hourChanged = cal.component(.hour, from: entry.timestamp) != cal.component(.hour, from: prev)
            || !cal.isDate(entry.timestamp, inSameDayAs: prev)
        if hourChanged { return (Self.hourMinute(entry.timestamp), false) }
        return (Self.minuteOnly(entry.timestamp), false)
    }

    private static func hourMinute(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d)
    }

    private static func minuteOnly(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = ":mm"; return f.string(from: d)
    }

    private func rowView(index: Int, entry: GlucoseEntry, metrics: VelocityMetrics, palette: Palette) -> some View {
        let rows = displayRows
        let (timeStr, isBold) = index < rows.count ? timestampLabel(index: index, rows: rows) : ("", false)
        let isHover = hoveredID == entry.id
        let valueColor: Color = entry.mmol < store.config.lowThreshold ? palette.low
            : (entry.mmol > store.config.highThreshold ? palette.high : palette.textMain)
        return HStack(spacing: 4) {
            Text(entry.formattedValue(useMmol: store.config.useMmol))
                .font(ThemeFont.mono(14, weight: isBold ? .semibold : .regular))
                .foregroundStyle(valueColor)
                .frame(width: 44, alignment: .leading)
            Text(metrics.trendArrow)
                .font(ThemeFont.ui(12))
                .foregroundStyle(palette.textDim)
                .frame(width: 16)
            Spacer()
            if isHover {
                let d = store.config.useMmol ? metrics.delta5mMmol : metrics.delta5mMmol * GlucoseEntry.mgdlToMmol
                Text(store.config.useMmol ? String(format: "%+.1f", d) : String(format: "%+.0f", d))
                    .font(ThemeFont.mono(10))
                    .foregroundStyle(palette.textLabel)
            }
            Text(timeStr)
                .font(ThemeFont.mono(14, weight: isBold ? .semibold : .regular))
                .foregroundStyle(palette.textDim)
        }
        .padding(.vertical, 1.5)
        .padding(.horizontal, 4)
        .background(isHover ? palette.grid.opacity(0.25) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .onHover { hovering in
            hoveredID = hovering ? entry.id : nil
            store.highlightedEntryID = hovering ? entry.id : nil
        }
    }

    // MARK: TIR micro-ribbon (3px)

    private func tirRibbon(palette: Palette) -> some View {
        let s = store.stats24h
        let total = max(1, s.tirInPercent + s.tirLowPercent + s.tirHighPercent)
        return GeometryReader { geo in
            let w = geo.size.width
            HStack(spacing: 0) {
                Rectangle().fill(palette.refLow)
                    .frame(width: w * CGFloat(s.tirLowPercent / total))
                Rectangle().fill(palette.line)
                    .frame(width: w * CGFloat(s.tirInPercent / total))
                Rectangle().fill(palette.refHigh)
                    .frame(width: w * CGFloat(s.tirHighPercent / total))
            }
            .clipShape(RoundedRectangle(cornerRadius: 1.5))
        }
        .frame(height: 3)
        .padding(.top, 6)
        .help(String(format: "24h TIR %.0f%% · Low %.0f%% · High %.0f%%", s.tirInPercent, s.tirLowPercent, s.tirHighPercent))
    }

    // MARK: Cycleable 2-row stats footer

    private func statsFooter(palette: Palette) -> some View {
        let s24 = store.stats24h
        let s7 = store.stats7d
        let useMmol = store.config.useMmol
        // SD/Avg follow the display unit; A1C/GMI/TIR/CV are unitless.
        func sd(_ s: WindowStats) -> String {
            useMmol ? String(format: "%.2f", s.stdDevMmol) : String(format: "%.1f", s.stdDevMmol * GlucoseEntry.mgdlToMmol)
        }
        func avg(_ s: WindowStats) -> String {
            useMmol ? String(format: "%.1f", s.meanMmol) : String(format: "%.0f", s.meanMgdl)
        }
        func cell(_ text: String) -> some View {
            Text(text)
                .font(ThemeFont.mono(10))
                .foregroundStyle(palette.textLabel)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        return VStack(spacing: 2) {
            HStack(spacing: 6) {
                Text("24h").font(ThemeFont.mono(10, weight: .medium)).foregroundStyle(palette.textLabel).frame(width: 26, alignment: .leading)
                switch statsPage {
                case 0: cell(String(format: "A1C %.1f%%   SD %@", s24.eA1C, sd(s24)))
                case 1: cell(String(format: "TIR %.0f%%   CV %.0f%%", s24.tirInPercent, s24.cvPercent))
                default: cell(String(format: "GMI %.1f%%   Avg %@", s24.gmi, avg(s24)))
                }
            }
            HStack(spacing: 6) {
                Text("7d").font(ThemeFont.mono(10, weight: .medium)).foregroundStyle(palette.textLabel).frame(width: 26, alignment: .leading)
                switch statsPage {
                case 0: cell(String(format: "%.1f%%          %@", s7.eA1C, sd(s7)))
                case 1: cell(String(format: "%.0f%%         %.0f%%", s7.tirInPercent, s7.cvPercent))
                default: cell(String(format: "%.1f%%        %@", s7.gmi, avg(s7)))
                }
            }
        }
        .padding(.top, 6)
        .contentShape(Rectangle())
        .onTapGesture { statsPage = (statsPage + 1) % 3 }
        .help("Click to cycle A1C/SD → TIR/CV → GMI/Avg")
    }
}

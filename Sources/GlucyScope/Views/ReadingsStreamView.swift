import SwiftUI

// MARK: - ReadingsStreamView (1m/5m list + TIR ribbon + cycleable stats footer)

struct ReadingsStreamView: View {
    @Environment(GlucoseStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme

    @State private var statsPage = 0
    @State private var hoveredID: ReadingStreamRow.ID?

    var body: some View {
        let palette = Palette.current(colorScheme)
        let mirror = MirrorController.shared
        let traces = mirror.selectedHistoryTraces
        let multisensor = traces.count > 1
        let primaryID = mirror.selectedSensor?.id
        let rows = multisensor
            ? ReadingStreamRow.merge(traces, fiveMinute: store.streamMode5m)
            : ReadingStreamRow.sample(store.entries, fiveMinute: store.streamMode5m)
        VStack(spacing: 0) {
            headerControl(palette: palette)
            streamList(rows: rows, multisensor: multisensor, primaryID: primaryID, palette: palette)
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
            .help(store.streamMode5m ? "About five minutes between readings from each sensor" : "Every available reading at its original time")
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

    private func streamList(rows: [ReadingStreamRow], multisensor: Bool, primaryID: String?, palette: Palette) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 1) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    let (time, first) = timestampLabel(index: index, rows: rows)
                    rowView(row, time: time, first: first, multisensor: multisensor,
                            highlightsPrimary: !multisensor || row.sensor?.id == primaryID, palette: palette)
                }
            }
        }
        .frame(height: 215)
    }

    private func timestampLabel(index: Int, rows: [ReadingStreamRow]) -> (String, Bool) {
        let date = rows[index].entry.timestamp
        guard index > 0 else { return (Self.hourMinute(date), true) }
        let cal = Calendar.current
        let prev = rows[index - 1].entry.timestamp
        let hourChanged = cal.component(.hour, from: date) != cal.component(.hour, from: prev)
            || !cal.isDate(date, inSameDayAs: prev)
        return (hourChanged ? Self.hourMinute(date) : Self.minuteOnly(date), false)
    }

    private static func hourMinute(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d)
    }

    private static func minuteOnly(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = ":mm"; return f.string(from: d)
    }

    private func rowView(_ row: ReadingStreamRow, time: String, first: Bool, multisensor: Bool,
                         highlightsPrimary: Bool, palette: Palette) -> some View {
        let entry = row.entry
        let metrics = row.metrics
        let isHover = hoveredID == row.id
        let valueColor: Color = entry.mmol < store.config.lowThreshold ? palette.low
            : (entry.mmol > store.config.highThreshold ? palette.high : palette.textMain)
        let d = store.config.useMmol ? metrics.delta5mMmol : metrics.delta5mMmol * GlucoseEntry.mgdlToMmol
        let delta = store.config.useMmol ? String(format: "%+.1f", d) : String(format: "%+.0f", d)
        return HStack(spacing: 4) {
            Text(entry.formattedValue(useMmol: store.config.useMmol))
                .font(ThemeFont.mono(14, weight: first ? .semibold : .regular))
                .foregroundStyle(valueColor)
                .frame(width: 44, alignment: .leading)
            Text(metrics.trendArrow)
                .font(ThemeFont.ui(12))
                .foregroundStyle(palette.textDim)
                .frame(width: 16)
            if let sensor = row.sensor {
                Text(row.sensorLabel ?? sensor.family)
                    .font(ThemeFont.mono(9))
                    .foregroundStyle(highlightsPrimary ? palette.line : PopoverChartView.comparisonColor(id: sensor.id, scheme: colorScheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityLabel("\(sensor.family) \(sensor.displayName)")
            }
            Spacer(minLength: 0)
            if isHover && !multisensor {
                Text(delta)
                    .font(ThemeFont.mono(10))
                    .foregroundStyle(palette.textLabel)
            }
            Text(time)
                .font(ThemeFont.mono(14, weight: first ? .semibold : .regular))
                .foregroundStyle(palette.textDim)
        }
        .padding(.vertical, 1.5)
        .padding(.horizontal, 4)
        .background(isHover ? palette.grid.opacity(0.25) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .help(row.sensor.map { "\($0.family) · \($0.displayName) · \(Self.hourMinute(entry.timestamp)) · Δ \(delta)" } ?? "")
        .onHover { hovering in
            if hovering {
                hoveredID = row.id
                store.highlightedEntryID = highlightsPrimary ? entry.id : nil
            } else if hoveredID == row.id {
                hoveredID = nil
                store.highlightedEntryID = nil
            }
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


// MARK: - Sensor-attributed history

struct ReadingStreamRow: Identifiable {
    struct ID: Hashable {
        let sensor: String?
        let time: Int64
    }

    let entry: GlucoseEntry
    let metrics: VelocityMetrics
    let sensor: MirrorSensor?
    let sensorLabel: String?
    var id: ID { ID(sensor: sensor?.id, time: entry.id) }

    /// Downsample each sensor independently. Never average sources, invent a
    /// value, or attach one sensor's trend to another sensor's reading.
    static func sample(_ entries: [GlucoseEntry], fiveMinute: Bool,
                       sensor: MirrorSensor? = nil, label: String? = nil) -> [Self] {
        var rows: [Self] = []
        var last: Int64?
        for index in entries.indices.reversed() {
            let entry = entries[index]
            if fiveMinute, let last, last - entry.date < 270_000 { continue }
            rows.append(Self(entry: entry, metrics: VelocityMetrics.metrics(for: entries, at: index),
                             sensor: sensor, sensorLabel: label))
            last = entry.date
            if rows.count == 60 { break }
        }
        return rows
    }

    static func merge(_ traces: [MirrorTrace], fiveMinute: Bool) -> [Self] {
        let familyCounts = Dictionary(grouping: traces, by: { $0.sensor.family }).mapValues(\.count)
        let order = Dictionary(uniqueKeysWithValues: traces.enumerated().map { ($0.element.id, $0.offset) })
        return traces.flatMap { trace in
            let sensor = trace.sensor
            let label = familyCounts[sensor.family] == 1 ? sensor.family : sensor.displayName
            return sample(trace.entries, fiveMinute: fiveMinute, sensor: sensor, label: label)
        }.sorted { lhs, rhs in
            if lhs.entry.date != rhs.entry.date { return lhs.entry.date > rhs.entry.date }
            return order[lhs.sensor?.id ?? "", default: 0] < order[rhs.sensor?.id ?? "", default: 0]
        }
    }
}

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
        VStack(spacing: 0) {
            headerControl(palette: palette)
            if multisensor {
                let rows = ReadingStreamRow.aligned(traces, fiveMinute: store.streamMode5m)
                alignedStream(rows: rows, traces: traces, primaryID: primaryID, palette: palette)
            } else {
                streamList(rows: ReadingStreamRow.sample(store.entries, fiveMinute: store.streamMode5m), palette: palette)
            }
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

    private func streamList(rows: [ReadingStreamRow], palette: Palette) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 1) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    let (time, first) = timestampLabel(date: row.entry.timestamp,
                                                       previous: index > 0 ? rows[index - 1].entry.timestamp : nil)
                    rowView(row, time: time, first: first, palette: palette)
                }
            }
        }
        .frame(height: 215)
    }

    private static let sensorWidth: CGFloat = 50

    private func alignedStream(rows: [ReadingStreamRow.Aligned], traces: [MirrorTrace], primaryID: String?, palette: Palette) -> some View {
        let names = Dictionary(grouping: traces, by: { $0.sensor.family }).mapValues(\.count)
        return VStack(spacing: 2) {
            HStack(spacing: 4) {
                ForEach(traces) { trace in
                    Text(names[trace.sensor.family] == 1 ? trace.sensor.family : trace.sensor.displayName)
                        .font(ThemeFont.mono(9))
                        .foregroundStyle(sensorColor(trace.id, primaryID: primaryID, palette: palette))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: Self.sensorWidth)
                        .help("\(trace.sensor.family) · \(trace.sensor.displayName)")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 1) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        let (time, first) = timestampLabel(date: row.timestamp,
                                                           previous: index > 0 ? rows[index - 1].timestamp : nil)
                        HStack(spacing: 4) {
                            ForEach(traces.indices, id: \.self) { column in
                                let reading = row.readings[column]
                                let primary = traces[column].id == primaryID
                                HStack(spacing: 2) {
                                    if let reading {
                                        Text(reading.entry.formattedValue(useMmol: store.config.useMmol))
                                            .font(ThemeFont.mono(primary ? 14 : 12, weight: first ? .semibold : .regular))
                                        Text(reading.metrics.trendArrow)
                                            .font(ThemeFont.ui(primary ? 12 : 10))
                                    }
                                }
                                .foregroundStyle(sensorColor(traces[column].id, primaryID: primaryID, palette: palette))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .frame(width: Self.sensorWidth)
                                .help(reading.map { "\(traces[column].sensor.family) · \(Self.hourMinute($0.entry.timestamp))" } ?? "")
                            }
                            Spacer(minLength: 0)
                            Text(time)
                                .font(ThemeFont.mono(14, weight: first ? .semibold : .regular))
                                .foregroundStyle(palette.textDim)
                        }
                        .padding(.vertical, 1.5)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            let id = primaryID.flatMap { primary in
                                row.readings.compactMap { $0 }.first { $0.sensor?.id == primary }?.entry.id
                            }
                            if hovering { store.highlightedEntryID = id }
                            else if store.highlightedEntryID == id { store.highlightedEntryID = nil }
                        }
                    }
                }
            }
        }
        .frame(height: 215)
    }

    private func sensorColor(_ id: String, primaryID: String?, palette: Palette) -> Color {
        id == primaryID ? palette.line : PopoverChartView.comparisonColor(id: id, scheme: colorScheme)
    }

    private func timestampLabel(date: Date, previous: Date?) -> (String, Bool) {
        guard let previous else { return (Self.hourMinute(date), true) }
        let cal = Calendar.current
        let hourChanged = cal.component(.hour, from: date) != cal.component(.hour, from: previous)
            || !cal.isDate(date, inSameDayAs: previous)
        return (hourChanged ? Self.hourMinute(date) : Self.minuteOnly(date), false)
    }

    private static func hourMinute(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d)
    }

    private static func minuteOnly(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = ":mm"; return f.string(from: d)
    }

    private func rowView(_ row: ReadingStreamRow, time: String, first: Bool, palette: Palette) -> some View {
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
            Spacer()
            if isHover {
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
        .onHover { hovering in
            if hovering {
                hoveredID = row.id
                store.highlightedEntryID = entry.id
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
    var id: ID { ID(sensor: sensor?.id, time: entry.id) }

    /// Downsample each sensor independently. Never average sources, invent a
    /// value, or attach one sensor's trend to another sensor's reading.
    static func sample(_ entries: [GlucoseEntry], fiveMinute: Bool,
                       sensor: MirrorSensor? = nil) -> [Self] {
        var rows: [Self] = []
        var last: Int64?
        for index in entries.indices.reversed() {
            let entry = entries[index]
            if fiveMinute, let last, last - entry.date < 270_000 { continue }
            rows.append(Self(entry: entry, metrics: VelocityMetrics.metrics(for: entries, at: index),
                             sensor: sensor))
            last = entry.date
            if rows.count == 60 { break }
        }
        return rows
    }

    struct Aligned: Identifiable {
        struct ID: Hashable {
            let timeSlot: Int64
            let offset: Int
        }
        let id: ID
        let readings: [ReadingStreamRow?]
        var timestamp: Date { Date(timeIntervalSince1970: Double(id.timeSlot) / 1000) }
    }

    /// Keep a fixed column per sensor. A time slot contains only actual
    /// observations in that minute (or five-minute window), never carry-over.
    static func aligned(_ traces: [MirrorTrace], fiveMinute: Bool) -> [Aligned] {
        let bucket: Int64 = fiveMinute ? 300_000 : 60_000
        var slots: [Int64: [[ReadingStreamRow]]] = [:]
        for (column, trace) in traces.enumerated() {
            var previous: Int64?
            var count = 0
            for index in trace.entries.indices.reversed() {
                let entry = trace.entries[index]
                let slot = (entry.date / bucket) * bucket
                if fiveMinute && slot == previous { continue }
                previous = slot
                slots[slot, default: Array(repeating: [], count: traces.count)][column].append(
                    Self(entry: entry, metrics: VelocityMetrics.metrics(for: trace.entries, at: index), sensor: trace.sensor))
                count += 1
                if count == 60 { break }
            }
        }
        return slots.keys.sorted(by: >).flatMap { timeSlot -> [Aligned] in
            guard let columns = slots[timeSlot], let count = columns.map(\.count).max() else { return [] }
            return (0..<count).map { offset in
                Aligned(id: .init(timeSlot: timeSlot, offset: offset),
                        readings: columns.map { $0.indices.contains(offset) ? $0[offset] : nil })
            }
        }
    }
}

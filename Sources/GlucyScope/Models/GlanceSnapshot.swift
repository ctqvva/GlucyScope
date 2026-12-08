import Foundation

// MARK: - GlanceSnapshot (precomputed widget payload)
//
// The app writes this on every successful poll; the WidgetKit extension only
// renders it. No history parsing, no trend math inside the extension — fast
// timelines and no duplicated logic. Single source file compiled into both
// the app and the appex (dependency-free: Foundation only).

public struct GlanceSnapshot: Codable, Sendable, Hashable {
    public struct Latest: Codable, Sendable, Hashable {
        public var date: Int64          // epoch ms
        public var sgv: Double          // mg/dL
        public var arrow: String        // JugglucoNG glyph (↑↑ ↑ ↗ → ↘ ↓ ↓↓)
        public var trendName: String    // DoubleUp … DoubleDown / Flat
        public var delta5mMgdl: Double

        public init(date: Int64, sgv: Double, arrow: String, trendName: String, delta5mMgdl: Double) {
            self.date = date
            self.sgv = sgv
            self.arrow = arrow
            self.trendName = trendName
            self.delta5mMgdl = delta5mMgdl
        }

        public var timestamp: Date { Date(timeIntervalSince1970: Double(date) / 1000.0) }

        public func formattedValue(useMmol: Bool) -> String {
            useMmol ? String(format: "%.1f", sgv / GlucoseEntry.mgdlToMmol) : String(format: "%.0f", sgv)
        }

        public func formattedDelta(useMmol: Bool) -> String {
            let d = useMmol ? delta5mMgdl / GlucoseEntry.mgdlToMmol : delta5mMgdl
            return useMmol ? String(format: "%+.1f", d) : String(format: "%+.0f", d)
        }
    }

    public struct SensorReading: Codable, Sendable, Hashable, Identifiable {
        public let id: String
        public let label: String
        public let family: String
        public let latest: Latest?
        public let ended: Bool
        public var isPrimary: Bool? = nil

        public func isStale(at date: Date) -> Bool {
            guard let latest else { return true }
            let age = date.timeIntervalSince(latest.timestamp)
            return ended || age >= GlanceSnapshot.staleInterval || age < -60
        }

        public var staleAt: Date? {
            ended ? nil : latest?.timestamp.addingTimeInterval(GlanceSnapshot.staleInterval)
        }

        public var statusLabel: String { ended ? "Ended" : latest == nil ? "No reading" : "Stale" }
    }

    public static let staleInterval: TimeInterval = 10 * 60

    public struct Stats: Codable, Sendable, Hashable {
        public var tirInPercent: Double
        public var eA1C: Double
        public var meanMgdl: Double

        public init(tirInPercent: Double, eA1C: Double, meanMgdl: Double) {
            self.tirInPercent = tirInPercent
            self.eA1C = eA1C
            self.meanMgdl = meanMgdl
        }
    }

    public var generatedAt: Int64       // epoch ms
    public var latest: Latest?
    public var useMmol: Bool
    public var lowMgdl: Double
    public var highMgdl: Double
    public var stats: Stats?
    public var sparkMgdl: [Double]      // ascending, ≤64 points, ~6h window
    public var historyCount: Int
    /// Optional for compatibility with snapshots written by earlier app builds.
    public var sensorReadings: [SensorReading]?

    public init(
        generatedAt: Int64,
        latest: Latest?,
        useMmol: Bool,
        lowMgdl: Double,
        highMgdl: Double,
        stats: Stats?,
        sparkMgdl: [Double],
        historyCount: Int,
        sensorReadings: [SensorReading]? = nil
    ) {
        self.generatedAt = generatedAt
        self.latest = latest
        self.useMmol = useMmol
        self.lowMgdl = lowMgdl
        self.highMgdl = highMgdl
        self.stats = stats
        self.sparkMgdl = sparkMgdl
        self.historyCount = historyCount
        self.sensorReadings = sensorReadings
    }

    public func timelineDates(from now: Date) -> [Date] {
        let slots = (0..<8).map { now.addingTimeInterval(Double($0) * 15 * 60) }
        let transitions = (sensorReadings ?? []).compactMap(\.staleAt)
            + [latest?.timestamp.addingTimeInterval(Self.staleInterval)].compactMap { $0 }
        let last = slots.last ?? now
        return Set(slots + transitions.filter { $0 > now && $0 < last }).sorted()
    }

    public func valueColor(sgv: Double) -> GlanceTone {
        if sgv < lowMgdl { return .low }
        if sgv > highMgdl { return .high }
        return .inRange
    }

    public static func build(
        entries: [GlucoseEntry],
        useMmol: Bool,
        lowMmol: Double,
        highMmol: Double,
        metrics: VelocityMetrics? = nil,
        sensorReadings: [SensorReading] = []
    ) -> GlanceSnapshot {
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        let latest = Self.latest(in: entries, metrics: metrics)
        let cutoff = now - 6 * 3600 * 1000
        let spark = Downsampler.lttb(entries.filter { $0.date >= cutoff }, threshold: 64).map(\.sgv)
        let stats: Stats? = {
            let s = StatsEngine.windowStats(label: "24h", entries: entries, days: 1, lowThreshold: lowMmol, highThreshold: highMmol)
            guard s.hasData else { return nil }
            return Stats(tirInPercent: s.tirInPercent, eA1C: s.eA1C, meanMgdl: s.meanMgdl)
        }()
        return GlanceSnapshot(
            generatedAt: now,
            latest: latest,
            useMmol: useMmol,
            lowMgdl: lowMmol * GlucoseEntry.mgdlToMmol,
            highMgdl: highMmol * GlucoseEntry.mgdlToMmol,
            stats: stats,
            sparkMgdl: spark,
            historyCount: entries.count,
            sensorReadings: sensorReadings.isEmpty ? nil : sensorReadings
        )
    }

    public static func latest(in entries: [GlucoseEntry], metrics: VelocityMetrics? = nil) -> Latest? {
        guard let entry = entries.last else { return nil }
        let m = metrics ?? VelocityMetrics.latest(in: entries)
        return Latest(date: entry.date, sgv: entry.sgv, arrow: m.trendArrow, trendName: m.trendName,
                      delta5mMgdl: m.delta5mMmol * GlucoseEntry.mgdlToMmol)
    }

    /// Gallery/placeholder payload (never empty, never stale-looking).
    public static var sample: GlanceSnapshot {
        let now = Int64(Date().timeIntervalSince1970 * 1000.0)
        var spark: [Double] = []
        for i in 0..<48 {
            let t = Double(i) / 47.0
            spark.append(95 + 22 * sin(t * 5.2) - 8 * t)
        }
        return GlanceSnapshot(
            generatedAt: now,
            latest: Latest(date: now - 60_000, sgv: 97, arrow: "→", trendName: "Flat", delta5mMgdl: 1.5),
            useMmol: true,
            lowMgdl: 3.4 * 18,
            highMgdl: 8.9 * 18,
            stats: Stats(tirInPercent: 94, eA1C: 5.5, meanMgdl: 97),
            sparkMgdl: spark,
            historyCount: 1393
        )
    }
}

public enum GlanceTone: String, Sendable {
    case low
    case inRange
    case high
}

// MARK: - Store (app writes, widget reads)
//
// The app is unsandboxed; the widget extension must be sandboxed (WidgetKit
// refuses unsandboxed extensions). Inside the sandbox, FileManager resolves
// Application Support to the extension's private container, so the path is
// built from the real home directory instead. The appex is entitled to read
// exactly this folder (home-relative-path.read-only exception).

public enum GlanceSnapshotStore {
    public static let fileName = "widget_state.json"

    public static func directory() -> URL {
        realHomeDirectory()
            .appendingPathComponent("Library/Application Support/GlucyScope", isDirectory: true)
    }

    private static func realHomeDirectory() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public static func write(_ snapshot: GlanceSnapshot) {
        let dir = directory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: dir.appendingPathComponent(fileName), options: .atomic)
        }
    }

    public static func read() -> GlanceSnapshot? {
        let url = directory().appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(GlanceSnapshot.self, from: data)
    }
}

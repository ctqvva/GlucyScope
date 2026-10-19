import Foundation

// MARK: - WindowStats (clinical statistics per time window)

public struct WindowStats: Hashable, Sendable {
    public let label: String
    public let count: Int
    public let meanMmol: Double
    public let meanMgdl: Double
    public let stdDevMmol: Double
    public let eA1C: Double
    public let gmi: Double
    public let cvPercent: Double
    public let tirInPercent: Double
    public let tirLowPercent: Double
    public let tirHighPercent: Double

    public static let empty = WindowStats(
        label: "—", count: 0, meanMmol: 0, meanMgdl: 0, stdDevMmol: 0,
        eA1C: 0, gmi: 0, cvPercent: 0,
        tirInPercent: 0, tirLowPercent: 0, tirHighPercent: 0
    )

    public var hasData: Bool { count > 0 }
}

public enum StatsEngine {
    /// Compute stats for entries newer than `days` (relative to `now`).
    public static func windowStats(
        label: String,
        entries: [GlucoseEntry],
        days: Double,
        lowThreshold: Double,
        highThreshold: Double,
        now: Date = Date()
    ) -> WindowStats {
        let cutoff = now.addingTimeInterval(-days * 86400)
        let cutoffMs = Int64(cutoff.timeIntervalSince1970 * 1000.0)
        let slice = entries.filter { $0.date >= cutoffMs }
        return statsForSlice(label: label, slice: slice, lowThreshold: lowThreshold, highThreshold: highThreshold)
    }

    public static func statsForSlice(
        label: String,
        slice: [GlucoseEntry],
        lowThreshold: Double,
        highThreshold: Double
    ) -> WindowStats {
        guard !slice.isEmpty else {
            return WindowStats(
                label: label, count: 0, meanMmol: 0, meanMgdl: 0, stdDevMmol: 0,
                eA1C: 0, gmi: 0, cvPercent: 0,
                tirInPercent: 0, tirLowPercent: 0, tirHighPercent: 0
            )
        }
        let n = Double(slice.count)
        var sum = 0.0
        for e in slice { sum += e.mmol }
        let mean = sum / n
        var variance = 0.0
        for e in slice {
            let d = e.mmol - mean
            variance += d * d
        }
        variance /= n
        let sd = sqrt(max(0, variance))
        let meanMgdl = mean * 18.0
        let eA1C = (meanMgdl + 46.7) / 28.7
        let gmi = 3.31 + (0.02392 * meanMgdl)
        let cv = mean > 1e-9 ? (sd / mean) * 100.0 : 0.0
        var inCount = 0
        var lowCount = 0
        var highCount = 0
        for e in slice {
            if e.mmol < lowThreshold { lowCount += 1 }
            else if e.mmol > highThreshold { highCount += 1 }
            else { inCount += 1 }
        }
        return WindowStats(
            label: label,
            count: slice.count,
            meanMmol: mean,
            meanMgdl: meanMgdl,
            stdDevMmol: sd,
            eA1C: eA1C,
            gmi: gmi,
            cvPercent: cv,
            tirInPercent: Double(inCount) / n * 100.0,
            tirLowPercent: Double(lowCount) / n * 100.0,
            tirHighPercent: Double(highCount) / n * 100.0
        )
    }

    public static func computeAll(
        entries: [GlucoseEntry],
        lowThreshold: Double,
        highThreshold: Double,
        now: Date = Date()
    ) -> [WindowStats] {
        [
            windowStats(label: "24h", entries: entries, days: 1, lowThreshold: lowThreshold, highThreshold: highThreshold, now: now),
            windowStats(label: "7d", entries: entries, days: 7, lowThreshold: lowThreshold, highThreshold: highThreshold, now: now),
            windowStats(label: "14d", entries: entries, days: 14, lowThreshold: lowThreshold, highThreshold: highThreshold, now: now),
            windowStats(label: "30d", entries: entries, days: 30, lowThreshold: lowThreshold, highThreshold: highThreshold, now: now),
        ]
    }

    /// TIR for an arbitrary custom range (used by the workbench).
    public static func tir(lowThreshold: Double, highThreshold: Double, entries: [GlucoseEntry]) -> (inRange: Double, low: Double, high: Double) {
        guard !entries.isEmpty else { return (0, 0, 0) }
        var lo = 0, hi = 0
        for e in entries {
            if e.mmol < lowThreshold { lo += 1 }
            else if e.mmol > highThreshold { hi += 1 }
        }
        let n = Double(entries.count)
        let lowPct = Double(lo) / n * 100.0
        let highPct = Double(hi) / n * 100.0
        return (100.0 - lowPct - highPct, lowPct, highPct)
    }
}

// MARK: - AGPBucket (96 x 15-minute modal-day buckets)

public struct AGPBucket: Hashable, Sendable, Identifiable {
    public var id: Int { index }
    public let index: Int          // 0..<96
    public let startMinute: Int    // minutes since midnight
    public let count: Int
    public let p10: Double         // mmol/L
    public let p25: Double
    public let p50: Double
    public let p75: Double
    public let p90: Double

    /// Minutes since midnight -> Date on a reference day for charting.
    public func referenceDate(calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: Date())
        return start.addingTimeInterval(Double(startMinute) * 60.0)
    }
}

public enum AGPEngine {
    public static let bucketCount = 96
    public static let bucketMinutes = 15

    /// Group entries by time-of-day into 96 buckets; percentiles in mmol/L.
    public static func build(from entries: [GlucoseEntry], calendar: Calendar = Calendar.current) -> [AGPBucket] {
        var groups = Array(repeating: [Double](), count: bucketCount)
        for e in entries {
            let comps = calendar.dateComponents([.hour, .minute], from: e.timestamp)
            let minuteOfDay = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            let idx = max(0, min(bucketCount - 1, minuteOfDay / bucketMinutes))
            groups[idx].append(e.mmol)
        }
        var out: [AGPBucket] = []
        out.reserveCapacity(bucketCount)
        for i in 0..<bucketCount {
            let vals = groups[i].sorted()
            guard !vals.isEmpty else { continue }
            out.append(AGPBucket(
                index: i,
                startMinute: i * bucketMinutes,
                count: vals.count,
                p10: percentile(vals, 0.10),
                p25: percentile(vals, 0.25),
                p50: percentile(vals, 0.50),
                p75: percentile(vals, 0.75),
                p90: percentile(vals, 0.90)
            ))
        }
        return out
    }

    /// Linear-interpolation percentile of a sorted array.
    public static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        guard sorted.count > 1 else { return sorted[0] }
        let pos = q * Double(sorted.count - 1)
        let lo = Int(floor(pos))
        let hi = Int(ceil(pos))
        if lo == hi { return sorted[lo] }
        let frac = pos - Double(lo)
        return sorted[lo] * (1 - frac) + sorted[hi] * frac
    }
}

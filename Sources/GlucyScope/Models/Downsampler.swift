import Foundation

// MARK: - Downsampler (Largest-Triangle-Three-Buckets + extrema lock)

public enum Downsampler {
    /// Split actual readings before downsampling: wide spacing between sampled points is not an outage.
    static func contiguousSegments(_ entries: [GlucoseEntry]) -> [[GlucoseEntry]] {
        var segments: [[GlucoseEntry]] = []
        for entry in entries {
            if let last = segments.last?.last, entry.date - last.date <= 15 * 60_000 {
                segments[segments.count - 1].append(entry)
            } else {
                segments.append([entry])
            }
        }
        return segments
    }

    struct ChartSample: Identifiable {
        let entry: GlucoseEntry
        let segmentStart: Int64
        let isolated: Bool
        var id: Int64 { entry.id }
    }

    /// Keep a proportional share of the plot budget per run, preserving endpoints and extrema.
    static func chartSamples(_ entries: [GlucoseEntry], threshold: Int) -> [ChartSample] {
        contiguousSegments(entries).flatMap { run -> [ChartSample] in
            let budget = max(3, threshold * run.count / entries.count)
            let start = run[0].date
            return lttb(run, threshold: budget).map {
                ChartSample(entry: $0, segmentStart: start, isolated: run.count == 1)
            }
        }
    }

    /// Downsample `entries` (chronologically ascending) to at most
    /// `threshold` points using LTTB. Always preserves first/last and
    /// guarantees the global min/max entries are present.
    public static func lttb(_ entries: [GlucoseEntry], threshold: Int) -> [GlucoseEntry] {
        guard threshold >= 3, entries.count > threshold else { return entries }
        let n = entries.count
        let data = entries

        func x(_ e: GlucoseEntry) -> Double { Double(e.date) }
        func y(_ e: GlucoseEntry) -> Double { e.mmol }

        var sampled: [GlucoseEntry] = []
        sampled.reserveCapacity(threshold)
        sampled.append(data[0])

        // Bucket size for the middle (threshold - 2) buckets.
        let bucketCount = threshold - 2
        let every = Double(n - 2) / Double(bucketCount)

        var a = 0 // index of previously selected point
        for i in 0..<bucketCount {
            let rangeStart = Int(floor(Double(i) * every)) + 1
            let rangeEnd = Int(floor(Double(i + 1) * every)) + 1
            let rangeEndClamped = min(rangeEnd, n - 1)

            // Average (t, y) center of the NEXT bucket.
            let nextStart = Int(floor(Double(i + 1) * every)) + 1
            let nextEnd = Int(floor(Double(i + 2) * every)) + 1
            let nextEndClamped = min(nextEnd, n)
            var avgX = 0.0
            var avgY = 0.0
            var avgN = 0
            if nextStart < n {
                let upper = min(nextEndClamped, n)
                for j in nextStart..<upper {
                    avgX += x(data[j])
                    avgY += y(data[j])
                    avgN += 1
                }
                if avgN > 0 {
                    avgX /= Double(avgN)
                    avgY /= Double(avgN)
                } else {
                    avgX = x(data[n - 1])
                    avgY = y(data[n - 1])
                }
            } else {
                avgX = x(data[n - 1])
                avgY = y(data[n - 1])
            }

            let ax = x(data[a])
            let ay = y(data[a])

            var bestArea = -1.0
            var bestIndex = rangeStart
            let upper = min(rangeEndClamped, n - 1)
            if rangeStart <= upper {
                for j in rangeStart...upper {
                    // Area = |(tA - tC)(yB - yA) - (tA - tB)(yC - yA)|
                    let area = abs((ax - avgX) * (y(data[j]) - ay) - (ax - x(data[j])) * (avgY - ay))
                    if area > bestArea {
                        bestArea = area
                        bestIndex = j
                    }
                }
            }
            sampled.append(data[bestIndex])
            a = bestIndex
        }
        sampled.append(data[n - 1])

        // MARK: Extrema guarantee
        var minEntry = data[0]
        var maxEntry = data[0]
        for e in data {
            if e.sgv < minEntry.sgv { minEntry = e }
            if e.sgv > maxEntry.sgv { maxEntry = e }
        }
        let ids = Set(sampled.map(\.id))
        var missing: [GlucoseEntry] = []
        if !ids.contains(minEntry.id) { missing.append(minEntry) }
        if !ids.contains(maxEntry.id) { missing.append(maxEntry) }
        if !missing.isEmpty {
            var combined = sampled + missing
            combined.sort { $0.date < $1.date }
            return combined
        }
        return sampled
    }
}

import Foundation

// MARK: - JugglucoNG trend engine (exact Swift port)
//
// Ported from JugglucoNG `Common/src/main/java/tk/glucodata/`:
//   - logic/TrendEngine.kt  (recency-weighted cadence-scaled regression)
//   - ExchangeTrend.java     (rate → 7-state arrow mapping + deriveRate)
//   - TrendArrowAngle.java   (45°/unit rotation math)
//   - TrendWindows.kt        (per-row measurement window)
//   - DisplayTrendSource.kt  (25-min supply ceiling anchored at newest)
//   - GlucoseValuePlausibility.kt (display plausibility gate)
//
// All rates are mg/dL per minute. Two discrete mappings coexist upstream
// and both are ported:
//   - TrendEngine.stateFor (±0.5/±1/±2): the estimator's own classification,
//     used for the on-screen/menu-bar glyph via TrendResult.state.
//   - ExchangeTrend.fromRate (±1/±2/±3, glyphs ↑↑ ↑ ↗ → ↘ ↓ ↓↓): the wire
//     format other apps and exports consume (OutboundApi {trend_arrow}).
// Glyphs are identical; only the boundaries differ. Unknown serializes as
// "" over the wire; UI maps it to "→".

// MARK: Constants shared with the engine

public enum TrendConstants {
    /// Engine-internal conversion (JugglucoNG GlucoseFormatter.MGDL_PER_MMOL).
    /// Display formatting in GlucyScope keeps AGENTS.md's 18.0 divisor;
    /// this constant is only used when the engine is fed mmol/L inputs.
    public static let mgdlPerMmol = 18.0182
    public static let maxPlausibleMgdl = 600.0
    public static let minStorableMgdl = 20.0
}

// MARK: - GlucoseValuePlausibility

public enum GlucoseValuePlausibility {
    public static func isPlausibleMgdl(_ value: Double) -> Bool {
        value.isFinite && value >= TrendConstants.minStorableMgdl && value <= TrendConstants.maxPlausibleMgdl
    }

    /// Display gate: only implausibly LARGE values are rejected; a very low
    /// reading is still a reading. Mirrors JugglucoNG exactly.
    public static func isPlausibleDisplayValue(_ value: Double, isMmol: Bool) -> Bool {
        guard value.isFinite, value > 0 else { return false }
        let mgdl = isMmol ? value * TrendConstants.mgdlPerMmol : value
        return mgdl <= TrendConstants.maxPlausibleMgdl
    }
}

// MARK: - ExchangeTrend (7-state rate classifier)

public enum ExchangeTrend {
    public static let unknown = 0
    public static let doubleUp = 1
    public static let singleUp = 2
    public static let fortyFiveUp = 3
    public static let flat = 4
    public static let fortyFiveDown = 5
    public static let singleDown = 6
    public static let doubleDown = 7

    /// Shortest/longest sample separation deriveRate accepts.
    public static let minDeriveGapMs: Int64 = 4 * 60_000
    public static let maxDeriveGapMs: Int64 = 20 * 60_000

    public static let names = ["", "DoubleUp", "SingleUp", "FortyFiveUp", "Flat", "FortyFiveDown", "SingleDown", "DoubleDown"]
    public static let arrows = ["", "\u{2191}\u{2191}", "\u{2191}", "\u{2197}", "\u{2192}", "\u{2198}", "\u{2193}", "\u{2193}\u{2193}"]
    public static let representativeRates: [Double] = [.nan, 3.5, 2.5, 1.5, 0, -1.5, -2.5, -3.5]

    public static func normalizeIndex(_ index: Int) -> Int {
        (unknown...doubleDown).contains(index) ? index : unknown
    }

    public static func nameForIndex(_ index: Int) -> String { names[normalizeIndex(index)] }

    /// Wire-exact glyph; unknown is "" (callers map to "→" for display).
    public static func arrowForIndex(_ index: Int) -> String { arrows[normalizeIndex(index)] }

    public static func displayArrowForIndex(_ index: Int) -> String {
        let a = arrowForIndex(index)
        return a.isEmpty ? "→" : a
    }

    public struct Resolved: Hashable, Sendable {
        public let index: Int
        public let name: String
        public let arrow: String
        public let rateMgdlPerMinute: Double
        public init(index: Int, rateMgdlPerMinute: Double) {
            let n = normalizeIndex(index)
            self.index = n
            self.name = names[n]
            self.arrow = arrows[n]
            self.rateMgdlPerMinute = rateMgdlPerMinute.isFinite ? rateMgdlPerMinute : representativeRates[n]
        }
        /// Display glyph with unknown mapped to flat.
        public var displayArrow: String { arrow.isEmpty ? "→" : arrow }
        public var isKnown: Bool { index != unknown }
    }

    public static func unknownTrend() -> Resolved { Resolved(index: unknown, rateMgdlPerMinute: .nan) }

    /// Exact thresholds from ExchangeTrend.fromRate.
    public static func fromRate(_ rateMgdlPerMinute: Double) -> Resolved {
        guard rateMgdlPerMinute.isFinite else { return unknownTrend() }
        if rateMgdlPerMinute >= 3.0 { return Resolved(index: doubleUp, rateMgdlPerMinute: rateMgdlPerMinute) }
        if rateMgdlPerMinute >= 2.0 { return Resolved(index: singleUp, rateMgdlPerMinute: rateMgdlPerMinute) }
        if rateMgdlPerMinute >= 1.0 { return Resolved(index: fortyFiveUp, rateMgdlPerMinute: rateMgdlPerMinute) }
        if rateMgdlPerMinute > -1.0 { return Resolved(index: flat, rateMgdlPerMinute: rateMgdlPerMinute) }
        if rateMgdlPerMinute > -2.0 { return Resolved(index: fortyFiveDown, rateMgdlPerMinute: rateMgdlPerMinute) }
        if rateMgdlPerMinute > -3.0 { return Resolved(index: singleDown, rateMgdlPerMinute: rateMgdlPerMinute) }
        return Resolved(index: doubleDown, rateMgdlPerMinute: rateMgdlPerMinute)
    }

    /// Last-resort two-sample rate. Below 4 min quantisation dominates;
    /// above 20 min the older sample no longer describes now.
    /// Mirrors ExchangeTrend.deriveRate + net/watchserver/common.hpp.
    public static func deriveRate(previousMgdl: Double, previousTimeMs: Int64, currentMgdl: Double, currentTimeMs: Int64) -> Double {
        guard previousMgdl > 0, currentMgdl > 0 else { return .nan }
        let gap = currentTimeMs - previousTimeMs
        guard gap >= minDeriveGapMs, gap <= maxDeriveGapMs else { return .nan }
        return (currentMgdl - previousMgdl) / (Double(gap) / 60000.0)
    }
}

// MARK: - TrendArrowAngle (shared rotation math)

public enum TrendArrowAngle {
    public static let degreesPerUnit: Double = 45
    public static let flatBelowRate: Double = 0.5

    /// Rotation in degrees for mg/dL/min; negative = tip up (rising),
    /// positive = down. Flat (|rate| ≤ 0.5), clamped to ±90.
    public static func rotationDegrees(rateMgdlPerMin: Double) -> Double {
        guard rateMgdlPerMin.isFinite else { return 0 }
        let magnitude = abs(rateMgdlPerMin)
        if magnitude <= flatBelowRate { return 0 }
        if magnitude < 1 {
            let rotation = 2 * degreesPerUnit * (magnitude - flatBelowRate)
            return rateMgdlPerMin > 0 ? -rotation : rotation
        }
        var rotation = -rateMgdlPerMin * degreesPerUnit
        rotation = min(90, max(-90, rotation))
        return rotation
    }
}

// MARK: - TrendEngine (recency-weighted, cadence-scaled regression)

/// Single velocity sample for the engine.
public struct TrendPoint: Hashable, Sendable {
    public let timestampMs: Int64
    /// Value in native units (mg/dL when isMmol == false).
    public let value: Double
    public let rawValue: Double
    public init(timestampMs: Int64, value: Double, rawValue: Double = 0) {
        self.timestampMs = timestampMs
        self.value = value
        self.rawValue = rawValue
    }
}

public enum TrendState: String, Hashable, Sendable, CaseIterable {
    case doubleUp = "DoubleUp"
    case singleUp = "SingleUp"
    case fortyFiveUp = "FortyFiveUp"
    case flat = "Flat"
    case fortyFiveDown = "FortyFiveDown"
    case singleDown = "SingleDown"
    case doubleDown = "DoubleDown"
    case unknown = ""

    /// JugglucoNG display glyphs (ExchangeTrend set).
    public var arrow: String {
        switch self {
        case .doubleUp: return "↑↑"
        case .singleUp: return "↑"
        case .fortyFiveUp: return "↗"
        case .flat: return "→"
        case .fortyFiveDown: return "↘"
        case .singleDown: return "↓"
        case .doubleDown: return "↓↓"
        case .unknown: return "→"
        }
    }
}

public struct TrendResult: Hashable, Sendable {
    /// Canonical velocity, mg/dL per minute.
    public let velocity: Double
    public let state: TrendState
    public let acceleration: Double
    public let confidence: Double
    public let noiseLevel: Double
    public init(velocity: Double, state: TrendState, acceleration: Double = 0, confidence: Double = 1, noiseLevel: Double = 0) {
        self.velocity = velocity
        self.state = state
        self.acceleration = acceleration
        self.confidence = confidence
        self.noiseLevel = noiseLevel
    }
}

public enum TrendEngine {
    public static let referenceCadenceMin = 5.0
    public static let referenceWindowMin = 20.0
    public static let minWindowMin = 8.0
    public static let maxWindowMin = 25.0
    public static let decayCadenceMultiple = 5.0
    /// Non-physiological adjacent jump that ends the regression window.
    public static let artifactThresholdMgdlPerMin = 20.0

    /// Which arrow a mg/dL/min rate is. Named so anything drawing from a
    /// rate this engine did not measure still lands on the same boundaries.
    public static func stateFor(velocity: Double) -> TrendState {
        if velocity > 2.0 { return .doubleUp }
        if velocity > 1.0 { return .singleUp }
        if velocity > 0.5 { return .fortyFiveUp }
        if velocity > -0.5 { return .flat }
        if velocity > -1.0 { return .fortyFiveDown }
        if velocity > -2.0 { return .singleDown }
        return .doubleDown
    }

    /// Sensor's actual interval: median of up to 12 recent forward gaps.
    /// Median, not mean: one disconnect gap must not stretch the estimate.
    public static func cadenceMinutes(newestFirst: [TrendPoint]) -> Double {
        var gaps: [Double] = []
        gaps.reserveCapacity(12)
        for i in 0..<(newestFirst.count - 1) {
            let gap = Double(newestFirst[i].timestampMs - newestFirst[i + 1].timestampMs) / 60000.0
            if gap > 0 { gaps.append(gap) }
            if gaps.count >= 12 { break }
        }
        guard !gaps.isEmpty else { return referenceCadenceMin }
        gaps.sort()
        return gaps[gaps.count / 2]
    }

    /// Regression window scaled to cadence: window ~ cadence^(1/3),
    /// anchored at 20 min / 5 min, clamped to 8–25 min.
    public static func trendWindowMillis(newestFirst: [TrendPoint]) -> Int64 {
        let scaled = referenceWindowMin * pow(cadenceMinutes(newestFirst: newestFirst) / referenceCadenceMin, 1.0 / 3.0)
        let clamped = min(maxWindowMin, max(minWindowMin, scaled))
        return Int64(clamped * 60000.0)
    }

    /// Recency-weighted least-squares slope over newestFirst (mg/dL/min).
    /// Weight exp(xMinutes / tau), tau = 5 × cadence; x ≤ 0 back from newest.
    public static func recencyWeightedSlope(
        newestFirst: [TrendPoint],
        usableCount: Int? = nil,
        valueMgDl: (TrendPoint) -> Double
    ) -> Double? {
        let usable = min(max(0, usableCount ?? newestFirst.count), newestFirst.count)
        guard usable >= 2 else { return nil }
        let tau = decayCadenceMultiple * cadenceMinutes(newestFirst: newestFirst)
        guard tau.isFinite, tau > 0 else { return nil }
        let newestTs = newestFirst[0].timestampMs
        var sw = 0.0, sx = 0.0, sy = 0.0, sxy = 0.0, sxx = 0.0
        for i in 0..<usable {
            let p = newestFirst[i]
            let xMinutes = Double(p.timestampMs - newestTs) / 60000.0
            let y = valueMgDl(p)
            guard y.isFinite else { return nil }
            let w = exp(xMinutes / tau)
            sw += w
            sx += w * xMinutes
            sy += w * y
            sxy += w * xMinutes * y
            sxx += w * xMinutes * xMinutes
        }
        let denom = sw * sxx - sx * sx
        guard denom > 1e-6 else { return nil }
        let slope = (sw * sxy - sx * sy) / denom
        return slope.isFinite ? slope : nil
    }

    /// Full estimator. Accepts either order (normalizes to newest-first).
    /// - Parameters:
    ///   - history: readings to regress over (already windowed by caller).
    ///   - useRaw: use rawValue lane when positive.
    ///   - isMmol: inputs are mmol/L (converted with 18.0182 internally).
    public static func calculateTrend(history: [TrendPoint], useRaw: Bool = false, isMmol: Bool) -> TrendResult {
        guard history.count >= 2 else { return TrendResult(velocity: 0, state: .flat, confidence: 0) }
        let ordered: [TrendPoint]
        if let first = history.first, let last = history.last, first.timestampMs < last.timestampMs {
            ordered = history.reversed()
        } else {
            ordered = history
        }
        func pointValue(_ p: TrendPoint) -> Double {
            if useRaw, p.rawValue > 0 { return p.rawValue }
            return p.value
        }
        // Gaps are not measurements: drop non-readings before measuring.
        let newestFirst = ordered.filter {
            GlucoseValuePlausibility.isPlausibleDisplayValue(pointValue($0), isMmol: isMmol)
        }
        guard newestFirst.count >= 2 else { return TrendResult(velocity: 0, state: .flat, confidence: 0) }

        let windowMillis = trendWindowMillis(newestFirst: newestFirst)
        let newestTs = newestFirst[0].timestampMs
        var validPoints: [TrendPoint] = []
        validPoints.reserveCapacity(min(30, newestFirst.count))
        for p in newestFirst {
            if newestTs - p.timestampMs > windowMillis { break }
            validPoints.append(p)
            if validPoints.count >= 30 { break }
        }
        guard validPoints.count >= 2 else { return TrendResult(velocity: 0, state: .flat, confidence: 0) }

        let conversion = isMmol ? TrendConstants.mgdlPerMmol : 1.0

        // Artifact guard: a >20 mg/dL/min adjacent jump (calibration step)
        // ends the window; only the newer segment describes the trend.
        var usable = validPoints.count
        for i in 0..<(validPoints.count - 1) {
            let p1 = validPoints[i], p2 = validPoints[i + 1]
            let dtMin = Double(p1.timestampMs - p2.timestampMs) / 60000.0
            if dtMin > 0,
               abs((pointValue(p1) - pointValue(p2)) * conversion / dtMin) > artifactThresholdMgdlPerMin {
                usable = i + 1
                break
            }
        }

        let velocity = recencyWeightedSlope(newestFirst: validPoints, usableCount: usable) {
            pointValue($0) * conversion
        } ?? 0

        // Noise: xDrip-style error variance of a 2nd-degree fit (parabola).
        // Fits slope and curves well (low noise), jitter poorly (high noise).
        var noiseLevel = 0.0
        let rawValues = validPoints.map { pointValue($0) }
        let spanMillis = newestTs - validPoints.last!.timestampMs
        if rawValues.count >= 4, spanMillis > 0 {
            let n = rawValues.count
            let xScale = Double(n - 1) / Double(spanMillis)
            var sx = 0.0, sx2 = 0.0, sx3 = 0.0, sx4 = 0.0, sy = 0.0, sxy = 0.0, sx2y = 0.0
            var xs: [Double] = []
            var ys: [Double] = []
            xs.reserveCapacity(n); ys.reserveCapacity(n)
            for i in 0..<n {
                let xi = Double(validPoints[i].timestampMs - newestTs) * xScale
                let yi = rawValues[i] * conversion
                xs.append(xi); ys.append(yi)
                let xi2 = xi * xi
                sx += xi; sx2 += xi2; sx3 += xi2 * xi; sx4 += xi2 * xi2
                sy += yi; sxy += xi * yi; sx2y += xi2 * yi
            }
            let det = Double(n) * (sx2 * sx4 - sx3 * sx3)
                - sx * (sx * sx4 - sx3 * sx2)
                + sx2 * (sx * sx3 - sx2 * sx2)
            if det != 0 {
                let detA = sy * (sx2 * sx4 - sx3 * sx3)
                    - sx * (sxy * sx4 - sx3 * sx2y)
                    + sx2 * (sxy * sx3 - sx2y * sx2)
                let detB = Double(n) * (sxy * sx4 - sx3 * sx2y)
                    - sy * (sx * sx4 - sx3 * sx2)
                    + sx2 * (sx * sx2y - sxy * sx2)
                let detC = Double(n) * (sx2 * sx2y - sxy * sx3)
                    - sx * (sx * sx2y - sxy * sx2)
                    + sy * (sx * sx3 - sx2 * sx2)
                let a = detA / det, b = detB / det, c = detC / det
                var sse = 0.0
                for i in 0..<n {
                    let pred = a + b * xs[i] + c * xs[i] * xs[i]
                    let r = ys[i] - pred
                    sse += r * r
                }
                noiseLevel = sse / Double(n)
            }
        }

        return TrendResult(velocity: velocity, state: stateFor(velocity: velocity), acceleration: 0, confidence: 1, noiseLevel: noiseLevel)
    }
}

// MARK: - DisplayTrendSource (supply ceiling: 25 min anchored at newest)

public enum DisplayTrendSource {
    public static let trendWindowMs: Int64 = 25 * 60_000

    /// Points for one arrow: history within 25 min anchored at the newest
    /// point (not wall clock — a now-anchored window drops the edge reading
    /// depending on load timing and flips the flat-zone glyph for a period).
    public static func supplyPoints(entriesAscending: [GlucoseEntry], throughIndex index: Int) -> [TrendPoint] {
        guard !entriesAscending.isEmpty, index >= 0, index < entriesAscending.count else { return [] }
        let newest = entriesAscending[index].date
        let cutoff = newest - trendWindowMs
        var out: [TrendPoint] = []
        var i = index
        while i >= 0, entriesAscending[i].date >= cutoff {
            let e = entriesAscending[i]
            out.append(TrendPoint(timestampMs: e.date, value: e.sgv))
            i -= 1
        }
        return out.reversed()
    }
}

// MARK: - TrendWindows (multi-row sweep helper)

public enum TrendWindows {
    public static let defaultWindowMs: Int64 = 35 * 60_000
}

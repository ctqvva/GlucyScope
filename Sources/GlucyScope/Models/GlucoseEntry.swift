import Foundation

// MARK: - GlucoseEntry
// Compatible with Juggluco `/sgv.json?brief_mode=Y` and Nightscout
// `/api/v1/entries/sgv.json`. Raw `sgv` is ALWAYS mg/dL, `date` is epoch ms.

public struct GlucoseEntry: Codable, Identifiable, Hashable, Sendable {
    public var id: Int64 { date }
    public let date: Int64
    public let sgv: Double
    public var delta: Double?
    public var direction: String?
    public var noise: Int?
    public var units_hint: String?

    public init(
        date: Int64,
        sgv: Double,
        delta: Double? = nil,
        direction: String? = nil,
        noise: Int? = nil,
        units_hint: String? = nil
    ) {
        self.date = date
        self.sgv = sgv
        self.delta = delta
        self.direction = direction
        self.noise = noise
        self.units_hint = units_hint
    }

    private enum CodingKeys: String, CodingKey {
        case date
        case sgv
        case delta
        case direction
        case noise
        case units_hint
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // date: Int64 (sometimes Double in the wild)
        if let d = try? c.decode(Int64.self, forKey: .date) {
            date = d
        } else if let d = try? c.decode(Double.self, forKey: .date) {
            date = Int64(d)
        } else if let s = try? c.decode(String.self, forKey: .date), let v = Int64(s) {
            date = v
        } else {
            throw DecodingError.dataCorruptedError(forKey: .date, in: c, debugDescription: "Missing date")
        }
        // sgv: Double or Int or String
        if let v = try? c.decode(Double.self, forKey: .sgv) {
            sgv = v
        } else if let v = try? c.decode(Int.self, forKey: .sgv) {
            sgv = Double(v)
        } else if let s = try? c.decode(String.self, forKey: .sgv), let v = Double(s) {
            sgv = v
        } else {
            throw DecodingError.dataCorruptedError(forKey: .sgv, in: c, debugDescription: "Missing sgv")
        }
        // delta: Double, Int, String, or missing
        if let v = try? c.decode(Double.self, forKey: .delta) {
            delta = v
        } else if let v = try? c.decode(Int.self, forKey: .delta) {
            delta = Double(v)
        } else {
            delta = try? c.decodeIfPresent(Double.self, forKey: .delta)
        }
        direction = try? c.decodeIfPresent(String.self, forKey: .direction)
        // noise: Int or String
        if let v = try? c.decode(Int.self, forKey: .noise) {
            noise = v
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .noise), let v = Int(s) {
            noise = v
        } else {
            noise = try? c.decodeIfPresent(Int.self, forKey: .noise)
        }
        units_hint = try? c.decodeIfPresent(String.self, forKey: .units_hint)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(date, forKey: .date)
        try c.encode(sgv, forKey: .sgv)
        try c.encodeIfPresent(delta, forKey: .delta)
        try c.encodeIfPresent(direction, forKey: .direction)
        try c.encodeIfPresent(noise, forKey: .noise)
        try c.encodeIfPresent(units_hint, forKey: .units_hint)
    }
}

// MARK: - Computed properties

public extension GlucoseEntry {
    static let mgdlToMmol = 18.0

    var timestamp: Date {
        Date(timeIntervalSince1970: Double(date) / 1000.0)
    }

    var mmol: Double {
        sgv / Self.mgdlToMmol
    }

    var displayValue: Double { mmol }

    func displayValue(useMmol: Bool) -> Double {
        useMmol ? mmol : sgv
    }

    func formattedValue(useMmol: Bool) -> String {
        if useMmol {
            return String(format: "%.1f", mmol)
        } else {
            return String(format: "%.0f", sgv)
        }
    }
}

// MARK: - Forecast point

public struct ForecastPoint: Hashable, Sendable, Identifiable {
    public var id: Double { offsetMinutes }
    public let date: Date
    public let valueMmol: Double
    public let offsetMinutes: Double

    public init(date: Date, valueMmol: Double, offsetMinutes: Double) {
        self.date = date
        self.valueMmol = valueMmol
        self.offsetMinutes = offsetMinutes
    }

    public func formattedValue(useMmol: Bool) -> String {
        useMmol ? String(format: "%.1f", valueMmol) : String(format: "%.0f", valueMmol * GlucoseEntry.mgdlToMmol)
    }
}

// MARK: - ForecastCone (JugglucoNG UncertaintyBands / PredictionBand)
//
// Exact port of the phone dashboard's prediction shading:
//   confidence(p) = clamp(0.88 − 0.62·√p, 0.18, 0.88), p = minutes/horizon
//   halfWidth   = 0.18 + (1 − c)·1.3 mmol/L  (mg/dL: 3.2 + (1−c)·24)
// The cone anchors at the latest reading with confidence 1 (half-width
// 0.18) and fans out along the tail. Fill fades 0.13 → 0.055 downstream.

public enum ForecastCone {
    public static let horizonMinutes = 30.0
    /// Whisper-fill for the cone on small multiples: the phone's 0.13 → 0.055
    /// gradient reads as a heavy blob at popover scale, so the tail band is
    /// a uniform neutral wash instead — clearly apart from the solid curve.
    public static let fillAlpha = 0.05

    public static func confidence(progress: Double) -> Double {
        min(0.88, max(0.18, 0.88 - 0.62 * sqrt(max(0.0, progress))))
    }

    /// Half-width in mmol/L (PredictionBand.halfWidth).
    public static func halfWidthMmol(confidence: Double) -> Double {
        0.18 + (1.0 - confidence) * 1.3
    }

    /// Half-width in display units for a forecast offset in minutes.
    public static func halfWidth(offsetMinutes: Double, useMmol: Bool) -> Double {
        let hw = halfWidthMmol(confidence: confidence(progress: offsetMinutes / horizonMinutes))
        return useMmol ? hw : hw * GlucoseEntry.mgdlToMmol
    }

    /// Half-width in display units at the anchor (latest reading).
    public static func anchorHalfWidth(useMmol: Bool) -> Double {
        let hw = halfWidthMmol(confidence: 1.0)
        return useMmol ? hw : hw * GlucoseEntry.mgdlToMmol
    }
}

// MARK: - VelocityMetrics (JugglucoNG TrendEngine)

public struct VelocityMetrics: Hashable, Sendable {
    /// Canonical velocity, mg/dL per minute (JugglucoNG TrendEngine).
    public let slopeMgdlPerMin: Double
    public let slopeMmolPerMin: Double
    public let delta5mMmol: Double
    public let tickDeltaMmol: Double
    public let trendArrow: String
    public let trendName: String
    public let sampleCount: Int

    public init(
        slopeMgdlPerMin: Double,
        slopeMmolPerMin: Double,
        delta5mMmol: Double,
        tickDeltaMmol: Double,
        trendArrow: String,
        trendName: String,
        sampleCount: Int
    ) {
        self.slopeMgdlPerMin = slopeMgdlPerMin
        self.slopeMmolPerMin = slopeMmolPerMin
        self.delta5mMmol = delta5mMmol
        self.tickDeltaMmol = tickDeltaMmol
        self.trendArrow = trendArrow
        self.trendName = trendName
        self.sampleCount = sampleCount
    }

    /// Backwards-compatible initializer (mmol slope; state from the engine).
    public init(slopeMmolPerMin: Double, delta5mMmol: Double, tickDeltaMmol: Double, trendArrow: String, sampleCount: Int) {
        let mgdl = slopeMmolPerMin * GlucoseEntry.mgdlToMmol
        let state = TrendEngine.stateFor(velocity: mgdl)
        self.init(
            slopeMgdlPerMin: mgdl,
            slopeMmolPerMin: slopeMmolPerMin,
            delta5mMmol: delta5mMmol,
            tickDeltaMmol: tickDeltaMmol,
            trendArrow: trendArrow,
            trendName: state.rawValue,
            sampleCount: sampleCount
        )
    }

    public static let flat = VelocityMetrics(
        slopeMgdlPerMin: 0, slopeMmolPerMin: 0, delta5mMmol: 0, tickDeltaMmol: 0,
        trendArrow: "→", trendName: "Flat", sampleCount: 0
    )

    /// JugglucoNG arrow for one entry: 25-min supply window anchored at the
    /// target (DisplayTrendSource), cadence-scaled recency-weighted
    /// regression (TrendEngine); glyph is the engine's own TrendState
    /// (TrendEngine.stateFor: ±0.5/±1/±2 mg/dL/min).
    public static func metrics(for entries: [GlucoseEntry], at index: Int) -> VelocityMetrics {
        guard !entries.isEmpty, index >= 0, index < entries.count else { return .flat }
        let target = entries[index]
        let previous: GlucoseEntry? = index > 0 ? entries[index - 1] : nil
        let tickDelta = previous.map { target.mmol - $0.mmol } ?? 0.0

        let supply = DisplayTrendSource.supplyPoints(entriesAscending: entries, throughIndex: index)
        guard supply.count >= 2 else {
            // Fewer than two readings behind: flat, never an invented
            // direction (TrendWindows.velocities). Surface explicit
            // Nightscout direction only when it names a known state.
            let known = knownDirectionArrow(target.direction)
            return VelocityMetrics(
                slopeMgdlPerMin: 0, slopeMmolPerMin: 0,
                delta5mMmol: tickDelta, tickDeltaMmol: tickDelta,
                trendArrow: known ?? "→", trendName: knownName(target.direction) ?? "Flat",
                sampleCount: supply.count
            )
        }

        let result = TrendEngine.calculateTrend(history: supply, useRaw: false, isMmol: false)
        let slopeMmol = result.velocity / GlucoseEntry.mgdlToMmol
        return VelocityMetrics(
            slopeMgdlPerMin: result.velocity,
            slopeMmolPerMin: slopeMmol,
            delta5mMmol: slopeMmol * 5.0,
            tickDeltaMmol: tickDelta,
            trendArrow: result.state.arrow,
            trendName: result.state.rawValue,
            sampleCount: supply.count
        )
    }

    /// Convenience for the latest entry.
    public static func latest(in entries: [GlucoseEntry]) -> VelocityMetrics {
        guard !entries.isEmpty else { return .flat }
        return metrics(for: entries, at: entries.count - 1)
    }

    /// Engine's own mapping (mg/dL/min → display glyph, ±0.5/±1/±2).
    public static func arrowForSlopeMgdl(_ v: Double) -> String {
        TrendEngine.stateFor(velocity: v).arrow
    }

    /// Legacy mmol entry point kept for callers; converted to mg/dL and
    /// mapped with the engine's own TrendEngine.stateFor.
    public static func arrowForSlope(_ m: Double) -> String {
        TrendEngine.stateFor(velocity: m * GlucoseEntry.mgdlToMmol).arrow
    }

    public static func fallbackArrow(direction: String?, tickDeltaMmol: Double) -> String {
        if let known = knownDirectionArrow(direction) { return known }
        // Single 1-minute tick cannot support deriveRate (4–20 min gate),
        // so there is no honest tick fallback: flat.
        return "→"
    }

    private static func knownDirectionArrow(_ direction: String?) -> String? {
        guard let d = direction?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty else { return nil }
        switch d {
        case "DoubleUp": return "↑↑"
        case "SingleUp": return "↑"
        case "FortyFiveUp": return "↗"
        case "Flat": return "→"
        case "FortyFiveDown": return "↘"
        case "SingleDown": return "↓"
        case "DoubleDown": return "↓↓"
        default: return nil
        }
    }

    private static func knownName(_ direction: String?) -> String? {
        guard let d = direction?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty else { return nil }
        switch d {
        case "DoubleUp", "SingleUp", "FortyFiveUp", "Flat", "FortyFiveDown", "SingleDown", "DoubleDown": return d
        default: return nil
        }
    }

    // MARK: 30-minute kinetic forecast

    /// Damped kinetic forecast from the 15-minute window before the latest
    /// entry. Returns 6 points at +5…+30 min.
    /// y(dt) = y0 + v·τ(1−e^(−dt/τ)) + ½·a·dt²·e^(−dt/12), τ = 18 min.
    public static func forecastPoints(from entries: [GlucoseEntry]) -> [ForecastPoint] {
        guard let latest = entries.last else { return [] }
        let y0 = latest.mmol
        let t0 = latest.timestamp
        let endMs = latest.date
        let recent5 = entries.filter { $0.date > endMs - 5 * 60_000 && $0.date <= endMs }
        let prior = entries.filter { $0.date > endMs - 15 * 60_000 && $0.date <= endMs - 5 * 60_000 }

        func slopeOf(_ slice: [GlucoseEntry]) -> Double? {
            guard slice.count >= 2 else { return nil }
            let base = slice[0].date
            var tM = 0.0, yM = 0.0
            for e in slice {
                tM += Double(e.date - base) / 60000.0
                yM += e.mmol
            }
            tM /= Double(slice.count); yM /= Double(slice.count)
            var n = 0.0, d = 0.0
            for e in slice {
                let t = Double(e.date - base) / 60000.0
                n += (t - tM) * (e.mmol - yM)
                d += (t - tM) * (t - tM)
            }
            guard d > 1e-12 else { return nil }
            return n / d
        }

        let v: Double
        if let s = slopeOf(recent5) {
            v = s
        } else if recent5.count == 1, let prev = entries.dropLast().last {
            let dtMin = max(0.5, Double(latest.date - prev.date) / 60000.0)
            v = (latest.mmol - prev.mmol) / dtMin
        } else if entries.count >= 2 {
            let prev = entries[entries.count - 2]
            let dtMin = max(0.5, Double(latest.date - prev.date) / 60000.0)
            v = (latest.mmol - prev.mmol) / dtMin
        } else {
            return []
        }

        let vPrev = slopeOf(prior) ?? v
        var a = (v - vPrev) / 7.5
        a = min(0.015, max(-0.015, a))

        let tau = 18.0
        let deltas = [5.0, 10.0, 15.0, 20.0, 25.0, 30.0]
        return deltas.map { dt in
            let y = y0 + v * tau * (1.0 - exp(-dt / tau)) + 0.5 * a * dt * dt * exp(-dt / 12.0)
            return ForecastPoint(
                date: t0.addingTimeInterval(dt * 60.0),
                valueMmol: max(1.0, y),
                offsetMinutes: dt
            )
        }
    }
}

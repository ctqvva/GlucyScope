import Foundation

// MARK: - JugglucoNG calibration (mirror/calibration/<serial>.json)
//
// The phone mirrors each sensor's fingerstick calibration profile. The maths is
// a line-for-line port of JugglucoNG's shared CalibrationMath.kt so the
// calibrated lanes here match the phone. It runs in the phone's display unit
// (the profile does not name it, so it is inferred from the fingerstick
// values): its guard rails (snap distances, MAD floors) are unit-dependent.

struct CalibrationProfile: Sendable, Hashable {
    struct Point: Sendable, Hashable {
        let timestamp: Int64      // ms
        let sensorValue: Double   // auto lane, display unit
        let sensorValueRaw: Double
        let userValue: Double
        let isEnabled: Bool
        let isRawMode: Bool
    }

    let sensorId: String
    let revision: Int64
    let rawEnabled: Bool
    let autoEnabled: Bool
    let hideInitialWhenCalibrated: Bool
    let applyToPast: Bool
    let lockPastHistory: Bool
    let keepDisabledHistory: Bool
    let weightMode: String
    let rawAlgorithm: String
    let autoAlgorithm: String
    let points: [Point]

    /// True when the profile's values are mmol/L.
    let isMmol: Bool

    /// Require the fields a sender includes even when deleting every point;
    /// the display parser alone is intentionally tolerant of older optional fields.
    static func isCompleteSnapshot(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sensorId = root["sensorId"] as? String, !sensorId.isEmpty,
              let rows = root["calibrations"] as? [[String: Any]] else { return false }
        return rows.allSatisfy {
            (($0["timestamp"] as? NSNumber)?.int64Value ?? 0) > 0 &&
                $0["sensorValue"] is NSNumber && $0["userValue"] is NSNumber
        }
    }

    init?(json: String) {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        sensorId = root["sensorId"] as? String ?? ""
        revision = (root["revision"] as? NSNumber)?.int64Value ?? 0
        rawEnabled = root["rawEnabled"] as? Bool ?? false
        autoEnabled = root["autoEnabled"] as? Bool ?? false
        hideInitialWhenCalibrated = root["hideInitialWhenCalibrated"] as? Bool ?? false
        applyToPast = root["applyToPast"] as? Bool ?? false
        lockPastHistory = root["lockPastHistory"] as? Bool ?? true
        keepDisabledHistory = root["keepDisabledHistory"] as? Bool ?? false
        weightMode = root["weightMode"] as? String ?? CalibrationMath.weightFresh
        rawAlgorithm = CalibrationMath.knownAlgorithm(root["rawAlgorithm"] as? String)
        autoAlgorithm = CalibrationMath.knownAlgorithm(root["autoAlgorithm"] as? String)
        var parsed: [Point] = []
        for item in root["calibrations"] as? [[String: Any]] ?? [] {
            let ts = (item["timestamp"] as? NSNumber)?.int64Value ?? 0
            guard ts > 0 else { continue }
            parsed.append(Point(
                timestamp: ts,
                sensorValue: (item["sensorValue"] as? NSNumber)?.doubleValue ?? 0,
                sensorValueRaw: (item["sensorValueRaw"] as? NSNumber)?.doubleValue ?? 0,
                userValue: (item["userValue"] as? NSNumber)?.doubleValue ?? 0,
                isEnabled: item["isEnabled"] as? Bool ?? true,
                isRawMode: item["isRawMode"] as? Bool ?? false
            ))
        }
        points = parsed
        let users = parsed.map(\.userValue).filter { $0 > 0 }.sorted()
        isMmol = users.isEmpty ? true : users[users.count / 2] < 35
    }

    func isEnabled(raw: Bool) -> Bool { raw ? rawEnabled : autoEnabled }

    /// CalibrationManager.getHistoryAwarePointsForSensor
    func calPoints(raw: Bool) -> [CalPoint] {
        let modePoints = points.filter { $0.isRawMode == raw }
        let mapped = modePoints.map {
            CalPoint(x: raw ? $0.sensorValueRaw : $0.sensorValue, y: $0.userValue,
                     timestamp: $0.timestamp, isEnabled: $0.isEnabled)
        }
        if !lockPastHistory || !keepDisabledHistory {
            return mapped.filter { $0.isEnabled }
        }
        return mapped.filter { $0.x.isFinite && $0.x > 0 && $0.y.isFinite && $0.y > 0 }
    }

    func tuning(raw: Bool) -> CalibrationTuning {
        CalibrationTuning(algorithm: raw ? rawAlgorithm : autoAlgorithm, weightMode: weightMode,
                          applyToPast: applyToPast, lockPastHistory: lockPastHistory,
                          keepDisabledHistory: keepDisabledHistory)
    }
}

/// Evaluates one lane of one profile over many readings.
struct LaneCalibrator: Sendable {
    let raw: Bool
    let unitFactor: Double         // mg/dL per profile unit (1 or 18.0182)
    let allPoints: [CalPoint]
    let earliest: CalPoint?
    let tuning: CalibrationTuning

    init?(profile: CalibrationProfile, raw: Bool) {
        guard profile.isEnabled(raw: raw) else { return nil }
        let points = profile.calPoints(raw: raw)
        let active = points.filter { $0.isEnabled }
        guard !active.isEmpty else { return nil }
        self.raw = raw
        self.unitFactor = profile.isMmol ? MirrorSensorData.mmolFactor : 1.0
        self.allPoints = points
        self.earliest = active.min { $0.timestamp < $1.timestamp }
        self.tuning = profile.tuning(raw: raw)
    }

    /// CalibrationManager.getCalibratedValue for one reading; mg/dL in, mg/dL out.
    func calibrate(mgdl: Double, timestampMs: Int64) -> Double {
        guard mgdl.isFinite, mgdl > 0 else { return mgdl }
        let value = mgdl / unitFactor
        let points = CalibrationMath.resolvePoints(allPoints, target: timestampMs, earliest: earliest, tuning: tuning)
        guard !points.isEmpty else { return mgdl }
        let computation = CalibrationMath.compute(algorithm: tuning.algorithm, target: value,
                                                  targetTimestamp: timestampMs, points: points, tuning: tuning)
        var calibrated = CalibrationMath.sanitize(computation, fallback: value)
        if !tuning.applyToPast {
            calibrated = CalibrationMath.applyPastPolicy(original: value, calibrated: calibrated,
                                                         target: timestampMs, points: points)
        }
        return calibrated * unitFactor
    }
}

// MARK: - CalibrationMath (port of tk.glucodata.data.calibration.CalibrationMath)

struct CalPoint: Sendable, Hashable {
    let x: Double
    let y: Double
    let timestamp: Int64
    let isEnabled: Bool
}

struct CalibrationTuning: Sendable, Hashable {
    let algorithm: String
    let weightMode: String
    let applyToPast: Bool
    let lockPastHistory: Bool
    let keepDisabledHistory: Bool
}

enum CalibrationMath {
    static let saneWeightedOLS = "sane_weighted_ols"
    static let xdripMedianSlope = "xdrip_median_slope"
    static let timeWeightedRobust = "time_weighted_robust_regression"
    static let elasticInterpolation = "elastic_time_weighted_interpolation"
    static let adaptiveEnsemble = "adaptive_ensemble"
    static let weightFresh = "fresh"
    static let weightStable = "stable"

    private static let hourMs = 3_600_000.0
    private static let pastBlendWindowMs: Int64 = 30 * 60 * 1000

    /// CalibrationAlgorithm.fromStorage: unknown values mean ADAPTIVE_ENSEMBLE.
    static func knownAlgorithm(_ value: String?) -> String {
        let known = [saneWeightedOLS, xdripMedianSlope, timeWeightedRobust, elasticInterpolation, adaptiveEnsemble]
        guard let value, known.contains(value) else { return adaptiveEnsemble }
        return value
    }

    static func resolvePoints(_ all: [CalPoint], target: Int64, earliest: CalPoint?, tuning: CalibrationTuning) -> [CalPoint] {
        guard tuning.lockPastHistory else { return all.filter(\.isEnabled) }
        let historical = all.filter { $0.timestamp <= target }
        let activeAt = historical.filter(\.isEnabled)
        let allActive = all.filter(\.isEnabled)
        var retired: [CalPoint] = []
        if tuning.keepDisabledHistory {
            retired = historical.filter { r in
                guard !r.isEnabled else { return false }
                let next = allActive.filter { $0.timestamp > r.timestamp }.map(\.timestamp).min()
                return next != nil && target < next!
            }
        }
        let result = (activeAt + retired).sorted { $0.timestamp < $1.timestamp }
        if result.isEmpty { return tuning.applyToPast && earliest != nil ? [earliest!] : [] }
        return result
    }

    static func applyPastPolicy(original: Double, calibrated: Double, target: Int64, points: [CalPoint]) -> Double {
        guard let first = points.map(\.timestamp).min() else { return calibrated }
        if target >= first { return calibrated }
        let blendStart = first - pastBlendWindowMs
        if target <= blendStart { return original }
        let blend = Float(min(1, max(0, Double(target - blendStart) / Double(pastBlendWindowMs))))
        // Kotlin computes this in Float.
        return Double(Float(original) + (Float(calibrated) - Float(original)) * blend)
    }

    static func sanitize(_ c: Computation, fallback: Double) -> Double {
        guard c.prediction.isFinite else { return fallback }
        return Double(Float(min(1000, max(0, c.prediction))))
    }

    struct Computation {
        let prediction: Double
        var slope: Double? = nil
        var intercept: Double? = nil
    }

    static func compute(algorithm: String, target: Double, targetTimestamp: Int64,
                        points: [CalPoint], tuning: CalibrationTuning) -> Computation {
        if points.count == 1 {
            return Computation(prediction: target + (points[0].y - points[0].x))
        }
        switch algorithm {
        case xdripMedianSlope: return xdrip(target, targetTimestamp, points, tuning)
        case timeWeightedRobust: return robust(target, targetTimestamp, points, tuning)
        case elasticInterpolation: return elastic(target, targetTimestamp, points, tuning)
        case adaptiveEnsemble: return ensemble(target, targetTimestamp, points, tuning)
        default: return sane(target, targetTimestamp, points, tuning)
        }
    }

    // MARK: Building blocks

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let mid = s.count / 2
        return s.count % 2 == 0 ? (s[mid - 1] + s[mid]) / 2 : s[mid]
    }

    private static func temporalWeight(_ pointTs: Int64, _ targetTs: Int64, past: Double, future: Double,
                                       _ tuning: CalibrationTuning) -> Double {
        let delta = Double(targetTs - pointTs) / hourMs
        let age = abs(delta)
        let base = delta >= 0 ? past : future
        let scale: Double
        switch tuning.weightMode {
        case weightFresh: scale = delta >= 0 ? 0.45 : 0.65
        case weightStable: scale = delta >= 0 ? 1.75 : 1.25
        default: scale = 1.0
        }
        return pow(0.5, age / max(base * scale, 0.1))
    }

    private static func weightedOffset(_ points: [CalPoint], _ weights: [Double]) -> Double {
        var sumW = 0.0, sumOffset = 0.0
        for i in points.indices {
            let w = max(weights[i], 0)
            sumW += w
            sumOffset += (points[i].y - points[i].x) * w
        }
        if sumW > 1e-9 { return sumOffset / sumW }
        return points.map { $0.y - $0.x }.reduce(0, +) / Double(points.count)
    }

    private struct Linear {
        let slope: Double
        let intercept: Double
        func predict(_ x: Double) -> Double { slope * x + intercept }
    }

    private static func weightedLinear(_ points: [CalPoint], _ weights: [Double], _ slopeMin: Double, _ slopeMax: Double) -> Linear? {
        guard points.count == weights.count, !points.isEmpty else { return nil }
        var sw = 0.0, swx = 0.0, swy = 0.0, swxy = 0.0, swx2 = 0.0
        for i in points.indices {
            let w = max(weights[i], 0), x = points[i].x, y = points[i].y
            sw += w; swx += w * x; swy += w * y; swxy += w * x * y; swx2 += w * x * x
        }
        guard sw > 1e-9 else { return nil }
        let denominator = sw * swx2 - swx * swx
        guard abs(denominator) > 1e-9 else { return nil }
        let slope = min(slopeMax, max(slopeMin, (sw * swxy - swx * swy) / denominator))
        let intercept = (swy - slope * swx) / sw
        guard slope.isFinite, intercept.isFinite else { return nil }
        return Linear(slope: slope, intercept: intercept)
    }

    /// Kotlin `minByOrNull`: first element with the smallest key.
    private static func minBy(_ points: [CalPoint], _ key: (CalPoint) -> Double) -> CalPoint? {
        var best: CalPoint?
        var bestKey = Double.infinity
        for p in points {
            let k = key(p)
            if best == nil || k < bestKey { best = p; bestKey = k }
        }
        return best
    }

    // MARK: Algorithms

    private static func sane(_ target: Double, _ ts: Int64, _ points: [CalPoint], _ tuning: CalibrationTuning) -> Computation {
        let newest = points.map(\.timestamp).max() ?? ts
        let weights = points.map { p -> Double in
            var w = temporalWeight(p.timestamp, ts, past: 18, future: 6, tuning)
            if p.timestamp == newest { w *= 1.25 }
            return w
        }
        let model = weightedLinear(points, weights, 0.65, 1.35)
        let fallback = target + weightedOffset(points, weights)
        let regression = model?.predict(target) ?? fallback
        if let nearest = minBy(points, { abs($0.x - target) + Double(abs($0.timestamp - ts)) / hourMs }) {
            let dx = abs(nearest.x - target)
            let dt = Double(abs(nearest.timestamp - ts)) / hourMs
            let snap = (1 / (1 + dx * 2.5)) * (1 / (1 + dt / 8)) * 0.25
            let anchor = target + (nearest.y - nearest.x)
            return Computation(prediction: regression * (1 - snap) + anchor * snap, slope: model?.slope, intercept: model?.intercept)
        }
        return Computation(prediction: regression, slope: model?.slope, intercept: model?.intercept)
    }

    private static func xdrip(_ target: Double, _ ts: Int64, _ points: [CalPoint], _ tuning: CalibrationTuning) -> Computation {
        // Kotlin sortedBy is stable; keep insertion order for ties.
        let indexed = points.enumerated().sorted {
            let a = abs($0.element.timestamp - ts), b = abs($1.element.timestamp - ts)
            return a == b ? $0.offset < $1.offset : a < b
        }.map(\.element)
        var working = Array(indexed.prefix(12))
        if working.isEmpty { working = points }
        var slopes: [Double] = []
        for i in 0..<working.count {
            for j in (i + 1)..<max(i + 1, working.count) {
                let dx = working[j].x - working[i].x
                if abs(dx) <= 1e-9 { continue }
                slopes.append((working[j].y - working[i].y) / dx)
            }
        }
        let offsetFallback = { () -> Double in
            let w = working.map { temporalWeight($0.timestamp, ts, past: 18, future: 6, tuning) }
            return target + weightedOffset(working, w)
        }
        guard !slopes.isEmpty else { return Computation(prediction: offsetFallback()) }
        let slope = min(1.40, max(0.60, median(slopes)))
        let intercept = median(working.map { $0.y - slope * $0.x })
        let prediction = slope * target + intercept
        return prediction.isFinite ? Computation(prediction: prediction, slope: slope, intercept: intercept)
                                   : Computation(prediction: offsetFallback())
    }

    private static func robust(_ target: Double, _ ts: Int64, _ points: [CalPoint], _ tuning: CalibrationTuning) -> Computation {
        let base = points.map { temporalWeight($0.timestamp, ts, past: 24, future: 8, tuning) }
        var weights = base
        guard var model = weightedLinear(points, weights, 0.60, 1.40) else {
            return Computation(prediction: target + weightedOffset(points, base))
        }
        for _ in 0..<4 {
            let residuals = points.map { $0.y - model.predict($0.x) }
            let mad = max(median(residuals.map { abs($0) }), 0.05)
            let scale = max(mad * 1.4826, 0.05)
            weights = base.indices.map { i in
                let u = residuals[i] / (1.5 * scale)
                let robustWeight = abs(u) <= 1 ? 1 : 1 / abs(u)
                return max(base[i] * robustWeight, 1e-4)
            }
            model = weightedLinear(points, weights, 0.60, 1.40) ?? model
        }
        let regression = model.predict(target)
        let offsetFallback = target + weightedOffset(points, weights)
        if regression.isFinite {
            return Computation(prediction: regression * 0.85 + offsetFallback * 0.15, slope: model.slope, intercept: model.intercept)
        }
        return Computation(prediction: offsetFallback)
    }

    private static func elastic(_ target: Double, _ ts: Int64, _ points: [CalPoint], _ tuning: CalibrationTuning) -> Computation {
        let scale = max(median(points.map { abs($0.x - target) }), 0.5)
        let local = points.map { p -> Double in
            let tw = temporalWeight(p.timestamp, ts, past: 14, future: 5, tuning)
            let proximity = 1 / (1 + pow(abs(p.x - target) / scale, 2))
            return max(tw * proximity, 1e-4)
        }
        let localModel = weightedLinear(points, local, 0.55, 1.45)
        let localPrediction = localModel?.predict(target) ?? (target + weightedOffset(points, local))
        let global = robust(target, ts, points, tuning).prediction
        let dominance = (local.max() ?? 0) / max(local.reduce(0, +), 1e-6)
        let alpha = min(0.90, max(0.35, 0.35 + 0.55 * dominance))
        var blended = localPrediction * alpha + global * (1 - alpha)
        if let nearest = minBy(points, { abs($0.x - target) }) {
            let dx = abs(nearest.x - target)
            let snap = (1 / (1 + dx * 3)) * 0.20
            blended = blended * (1 - snap) + (target + (nearest.y - nearest.x)) * snap
        }
        return Computation(prediction: blended, slope: localModel?.slope, intercept: localModel?.intercept)
    }

    private static func ensemble(_ target: Double, _ ts: Int64, _ points: [CalPoint], _ tuning: CalibrationTuning) -> Computation {
        let pSane = sane(target, ts, points, tuning).prediction
        let pXdrip = xdrip(target, ts, points, tuning).prediction
        let robustC = robust(target, ts, points, tuning)
        let elasticC = elastic(target, ts, points, tuning)
        let pRobust = robustC.prediction, pElastic = elasticC.prediction
        let predictions = [pSane, pXdrip, pRobust, pElastic]
        let center = median(predictions)
        let dispersion = max(predictions.map { abs($0 - center) }.reduce(0, +) / 4, 0.01)
        let harmony = min(1.0, max(0.20, 1 / (1 + dispersion)))
        let scale = max(median(points.map { abs($0.x - target) }), 0.5)
        let local = points.map { p -> Double in
            let tw = temporalWeight(p.timestamp, ts, past: 12, future: 4, tuning)
            let proximity = 1 / (1 + pow(abs(p.x - target) / scale, 2))
            return max(tw * proximity, 1e-4)
        }
        let dominance = (local.max() ?? 0) / max(local.reduce(0, +), 1e-6)
        var wSane = 0.20, wXdrip = 0.15, wRobust = 0.30, wElastic = 0.35 + 0.20 * dominance
        if harmony < 0.50 {
            wSane *= 0.85; wXdrip *= 0.70; wRobust *= 1.10; wElastic *= 1.10
        }
        let sumW = wSane + wXdrip + wRobust + wElastic
        var blended = (pSane * wSane + pXdrip * wXdrip + pRobust * wRobust + pElastic * wElastic) / sumW
        if let nearest = minBy(points, { abs($0.x - target) + Double(abs($0.timestamp - ts)) / hourMs }) {
            let dx = abs(nearest.x - target)
            let dt = Double(abs(nearest.timestamp - ts)) / hourMs
            let snap = (1 / (1 + dx * 2)) * (1 / (1 + dt / 6)) * 0.35
            blended = blended * (1 - snap) + (target + (nearest.y - nearest.x)) * snap
        }
        return Computation(prediction: blended, slope: robustC.slope ?? elasticC.slope,
                           intercept: robustC.intercept ?? elasticC.intercept)
    }
}

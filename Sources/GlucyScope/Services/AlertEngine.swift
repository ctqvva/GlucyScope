import Foundation
import UserNotifications

// MARK: - AlertEngine (native macOS notifications, rate-limited)

public enum AlertKind: String, Sendable, CaseIterable {
    case urgentLow
    case high
    case rapidFall
    case stale
}

@MainActor
public final class AlertEngine {
    public static let shared = AlertEngine()

    private var lastFired: [AlertKind: Date] = [:]
    private let minimumInterval: TimeInterval = 30 * 60  // 30 min per kind
    private var authorized = false

    private init() {}

    public func requestAuthorizationIfNeeded() {
        guard !authorized else { return }
        authorized = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    public func resetRateLimits() {
        lastFired.removeAll()
    }

    private func canFire(_ kind: AlertKind, now: Date) -> Bool {
        guard let last = lastFired[kind] else { return true }
        return now.timeIntervalSince(last) >= minimumInterval
    }

    private func post(title: String, body: String, kind: AlertKind) {
        let now = Date()
        guard canFire(kind, now: now) else { return }
        lastFired[kind] = now
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = (kind == .urgentLow) ? .defaultCritical : .default
        let request = UNNotificationRequest(
            identifier: "GlucyScope.\(kind.rawValue).\(Int(now.timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    /// Evaluate the latest reading + TrendEngine velocity against thresholds.
    public func evaluate(
        latest: GlucoseEntry?,
        metrics: VelocityMetrics?,
        minutesStale: Double?,
        config: AppConfiguration
    ) {
        guard config.alertsEnabled, let latest else { return }
        requestAuthorizationIfNeeded()
        let now = Date()
        let useMmol = config.useMmol
        func fmt(_ mmol: Double) -> String {
            useMmol ? String(format: "%.1f mmol/L", mmol) : String(format: "%.0f mg/dL", mmol * GlucoseEntry.mgdlToMmol)
        }

        if config.urgentLowAlertEnabled, latest.mmol < config.urgentLowThreshold {
            post(
                title: "Urgent Low Glucose",
                body: "\(fmt(latest.mmol)) — treat immediately.",
                kind: .urgentLow
            )
            return // urgent low suppresses companion alerts this tick
        }
        if config.highAlertEnabled, latest.mmol > config.highAlertThreshold {
            post(
                title: "High Glucose",
                body: "\(fmt(latest.mmol)) — above \(fmt(config.highAlertThreshold)).",
                kind: .high
            )
        }
        // Rapid fall = DoubleDown (≤ −2 mg/dL/min, TrendEngine.stateFor).
        // Same firing point as before (was < −0.11 mmol/L/min ≈ −1.98).
        if config.rapidFallAlertEnabled, let m = metrics, m.sampleCount >= 2,
           m.slopeMgdlPerMin <= -2.0 {
            let d5 = useMmol ? m.delta5mMmol : m.delta5mMmol * GlucoseEntry.mgdlToMmol
            let d5s = useMmol ? String(format: "%+.1f/5m", d5) : String(format: "%+.0f/5m", d5)
            post(
                title: "Rapid Fall",
                body: "Falling fast (\(m.trendArrow), \(d5s)).",
                kind: .rapidFall
            )
        }
        if config.staleAlertEnabled, let stale = minutesStale, stale > 20 {
            _ = now
            post(
                title: "Stale Sensor Data",
                body: String(format: "No reading for %.0f minutes.", stale),
                kind: .stale
            )
        }
    }
}

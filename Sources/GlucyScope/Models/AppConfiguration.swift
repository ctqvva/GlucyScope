import Foundation

// MARK: - AppConfiguration (user preferences + endpoints)

public enum EndpointMode: String, Codable, Sendable, CaseIterable {
    case jugglucoWeb
    case nightscout
}

public struct AppConfiguration: Codable, Sendable {
    public var primaryEndpoint: String
    public var primaryMode: EndpointMode
    public var fallbackEnabled: Bool
    public var fallbackEndpoint: String
    public var fallbackMode: EndpointMode

    public var lowThreshold: Double      // mmol/L, default 3.4
    public var highThreshold: Double    // mmol/L, default 8.9
    public var urgentLowThreshold: Double // mmol/L, default 3.0
    public var highAlertThreshold: Double // mmol/L, default 13.9

    public var useMmol: Bool
    public var showDeltaInMenuBar: Bool
    public var pollIntervalSeconds: Double
    public var retentionDays: Int

    public var alertsEnabled: Bool
    public var urgentLowAlertEnabled: Bool
    public var highAlertEnabled: Bool
    public var rapidFallAlertEnabled: Bool
    public var staleAlertEnabled: Bool

    public init(
        primaryEndpoint: String = "http://192.168.1.142:17580/sgv.json",
        primaryMode: EndpointMode = .jugglucoWeb,
        fallbackEnabled: Bool = false,
        fallbackEndpoint: String = "",
        fallbackMode: EndpointMode = .nightscout,
        lowThreshold: Double = 3.4,
        highThreshold: Double = 8.9,
        urgentLowThreshold: Double = 3.0,
        highAlertThreshold: Double = 13.9,
        useMmol: Bool = true,
        showDeltaInMenuBar: Bool = true,
        pollIntervalSeconds: Double = 15,
        retentionDays: Int = 32,
        alertsEnabled: Bool = true,
        urgentLowAlertEnabled: Bool = true,
        highAlertEnabled: Bool = true,
        rapidFallAlertEnabled: Bool = true,
        staleAlertEnabled: Bool = false
    ) {
        self.primaryEndpoint = primaryEndpoint
        self.primaryMode = primaryMode
        self.fallbackEnabled = fallbackEnabled
        self.fallbackEndpoint = fallbackEndpoint
        self.fallbackMode = fallbackMode
        self.lowThreshold = lowThreshold
        self.highThreshold = highThreshold
        self.urgentLowThreshold = urgentLowThreshold
        self.highAlertThreshold = highAlertThreshold
        self.useMmol = useMmol
        self.showDeltaInMenuBar = showDeltaInMenuBar
        self.pollIntervalSeconds = pollIntervalSeconds
        self.retentionDays = retentionDays
        self.alertsEnabled = alertsEnabled
        self.urgentLowAlertEnabled = urgentLowAlertEnabled
        self.highAlertEnabled = highAlertEnabled
        self.rapidFallAlertEnabled = rapidFallAlertEnabled
        self.staleAlertEnabled = staleAlertEnabled
    }

    public var sanitizedRetentionDays: Int {
        min(90, max(7, retentionDays))
    }

    public var effectiveFallbackURL: String? {
        guard fallbackEnabled else { return nil }
        let t = fallbackEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

// MARK: - Persistence (UserDefaults JSON blob)

public enum ConfigurationStore {
    private static let key = "GlucyScope.AppConfiguration.v1"

    public static func load() -> AppConfiguration {
        guard let data = UserDefaults.standard.data(forKey: key) else {
            return AppConfiguration()
        }
        do {
            return try JSONDecoder().decode(AppConfiguration.self, from: data)
        } catch {
            return AppConfiguration()
        }
    }

    public static func save(_ config: AppConfiguration) {
        do {
            let data = try JSONEncoder().encode(config)
            UserDefaults.standard.set(data, forKey: key)
        } catch {
            // Best-effort persistence; never crash over preferences.
        }
    }
}

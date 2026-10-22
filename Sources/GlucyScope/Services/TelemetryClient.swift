import Foundation

// MARK: - TelemetryClient (primary LAN + fallback cloud, gap-backfill counts)

public enum ActiveSource: String, Sendable {
    case primary
    case fallback
    case mirror      // JugglucoNG mirror / Clone
    case cache
    case none
}

public struct FetchResult: Sendable {
    public let entries: [GlucoseEntry]
    public let source: ActiveSource
    public let errorMessage: String?

    public init(entries: [GlucoseEntry], source: ActiveSource, errorMessage: String? = nil) {
        self.entries = entries
        self.source = source
        self.errorMessage = errorMessage
    }
}

public struct TelemetryClient: Sendable {
    public static let fullHistoryCount = 46500
    public static let coldStartCount = 1500

    public init() {}

    // MARK: LAN detection

    public func isPrivateLAN(urlString: String) -> Bool {
        guard let url = URL(string: urlString), let host = url.host?.lowercased() else { return false }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" { return true }
        if host.hasPrefix("192.168.") { return true }
        if host.hasPrefix("10.") { return true }
        // 172.16.0.0 – 172.31.255.255
        if host.hasPrefix("172.") {
            let parts = host.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) { return true }
        }
        if host.hasSuffix(".local") { return true }
        return false
    }

    public func timeoutFor(urlString: String, isFallback: Bool) -> TimeInterval {
        if isFallback { return 10.0 }
        return isPrivateLAN(urlString: urlString) ? 3.0 : 10.0
    }

    // MARK: Dynamic fetch counts (fixes the 1-minute 288 bug)

    /// Cold start (empty or < 20h span) -> 1500. Otherwise gap-aware.
    public func dynamicCount(existing: [GlucoseEntry], now: Date = Date()) -> Int {
        guard let latest = existing.last else { return Self.coldStartCount }
        guard let first = existing.first else { return Self.coldStartCount }
        let spanHours = Double(latest.date - first.date) / 3_600_000.0
        if existing.count < 50 || spanHours < 20 { return Self.coldStartCount }
        let minutesSinceLast = Int(now.timeIntervalSince(latest.timestamp) / 60.0)
        let count = minutesSinceLast + 15
        return min(1500, max(30, count))
    }

    // MARK: URL building

    public func requestURL(base: String, count: Int, mode: EndpointMode) -> URL? {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var s = trimmed
        let joiner = s.contains("?") ? "&" : "?"
        s += "\(joiner)count=\(count)"
        if mode == .jugglucoWeb && !s.contains("brief_mode") {
            s += "&brief_mode=Y"
        }
        return URL(string: s)
    }

    // MARK: Fetch

    public func fetch(count: Int, base: String, mode: EndpointMode, timeout: TimeInterval) async -> [GlucoseEntry]? {
        guard let url = requestURL(base: base, count: count, mode: mode) else { return nil }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard !data.isEmpty else { return nil }
            let decoder = JSONDecoder()
            if let arr = try? decoder.decode([GlucoseEntry].self, from: data), !arr.isEmpty {
                return arr.sorted { $0.date < $1.date }
            }
            // Nightscout sometimes returns a single object or wrapped payload.
            if let single = try? decoder.decode(GlucoseEntry.self, from: data) {
                return [single]
            }
            return nil
        } catch {
            return nil
        }
    }

    /// Primary with automatic fallback. Returns source for the status bar.
    public func fetchWithFailover(
        count: Int,
        primaryBase: String,
        primaryMode: EndpointMode,
        fallbackBase: String?,
        fallbackMode: EndpointMode
    ) async -> FetchResult {
        let primaryTimeout = timeoutFor(urlString: primaryBase, isFallback: false)
        if let got = await fetch(count: count, base: primaryBase, mode: primaryMode, timeout: primaryTimeout), !got.isEmpty {
            return FetchResult(entries: got, source: .primary)
        }
        if let fb = fallbackBase?.trimmingCharacters(in: .whitespacesAndNewlines), !fb.isEmpty {
            if let got = await fetch(count: count, base: fb, mode: fallbackMode, timeout: 10.0), !got.isEmpty {
                return FetchResult(entries: got, source: .fallback)
            }
            return FetchResult(entries: [], source: .none, errorMessage: "Primary and fallback unreachable")
        }
        return FetchResult(entries: [], source: .none, errorMessage: "Primary unreachable")
    }
}

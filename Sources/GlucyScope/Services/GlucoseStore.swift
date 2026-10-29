import Foundation
import Observation
import OSLog
import WidgetKit

// MARK: - GlucoseStore (observable state machine + gap-backfill timer)

@MainActor
@Observable
public final class GlucoseStore {
    public static let shared = GlucoseStore()

    public var entries: [GlucoseEntry] = []
    public var config: AppConfiguration {
        didSet { ConfigurationStore.save(config) }
    }
    public var activeSource: ActiveSource = .none
    public var lastFetchDate: Date?
    public var lastError: String?
    public var isLoading = false
    public var horizonHours: Double = 24
    public var streamMode5m = false
    public var highlightedEntryID: Int64?

    private let client = TelemetryClient()
    private let storage = StorageManager.shared
    private var pollTask: Task<Void, Never>?
    private var didColdStart = false
    private var lastWidgetReloadKey: Int64?

    private init() {
        self.config = ConfigurationStore.load()
        self.entries = storage.loadEntries()
        if !entries.isEmpty { activeSource = .cache }
        publishGlanceSnapshot()
    }

    // MARK: Derived

    public var sortedEntries: [GlucoseEntry] { entries }

    public var latestEntry: GlucoseEntry? { entries.last }

    public var latestMetrics: VelocityMetrics {
        VelocityMetrics.latest(in: entries)
    }

    public func metrics(at entry: GlucoseEntry) -> VelocityMetrics {
        guard let idx = entries.lastIndex(where: { $0.date == entry.date }) else {
            return .flat
        }
        return VelocityMetrics.metrics(for: entries, at: idx)
    }

    public var forecast: [ForecastPoint] {
        VelocityMetrics.forecastPoints(from: entries)
    }

    public var minutesSinceLastReading: Double? {
        guard let latest = entries.last else { return nil }
        return max(0, Date().timeIntervalSince(latest.timestamp) / 60.0)
    }

    public var isStale: Bool {
        guard let m = minutesSinceLastReading else { return true }
        return m > 10
    }

    public func visibleEntries(horizonHours: Double) -> [GlucoseEntry] {
        let cutoffMs = Int64((Date().addingTimeInterval(-horizonHours * 3600)).timeIntervalSince1970 * 1000.0)
        return entries.filter { $0.date >= cutoffMs }
    }

    public var stats24h: WindowStats {
        StatsEngine.windowStats(label: "24h", entries: entries, days: 1, lowThreshold: config.lowThreshold, highThreshold: config.highThreshold)
    }

    public var stats7d: WindowStats {
        StatsEngine.windowStats(label: "7d", entries: entries, days: 7, lowThreshold: config.lowThreshold, highThreshold: config.highThreshold)
    }

    public var stats14d: WindowStats {
        StatsEngine.windowStats(label: "14d", entries: entries, days: 14, lowThreshold: config.lowThreshold, highThreshold: config.highThreshold)
    }

    public var stats30d: WindowStats {
        StatsEngine.windowStats(label: "30d", entries: entries, days: 30, lowThreshold: config.lowThreshold, highThreshold: config.highThreshold)
    }

    // MARK: Polling lifecycle

    public func startPolling() {
        stopPolling()
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshNow()
            while !Task.isCancelled {
                let interval = max(5, self.config.pollIntervalSeconds)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { break }
                await self.refreshNow()
            }
        }
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: Fetch

    public func refreshNow() async {
        if isLoading { return }
        // A live JugglucoNG mirror is authoritative; HTTP is the fallback.
        if MirrorController.shared.isProvidingData { return }
        isLoading = true
        defer { isLoading = false }

        let count = client.dynamicCount(existing: entries)
        let result = await client.fetchWithFailover(
            count: count,
            primaryBase: config.primaryEndpoint,
            primaryMode: config.primaryMode,
            fallbackBase: config.effectiveFallbackURL,
            fallbackMode: config.fallbackMode
        )
        if !result.entries.isEmpty {
            entries = storage.mergeAndSave(
                current: entries,
                incoming: result.entries,
                retentionDays: config.sanitizedRetentionDays
            )
            activeSource = result.source
            lastFetchDate = Date()
            lastError = nil
            didColdStart = true
            publishGlanceSnapshot()
            AlertEngine.shared.evaluate(
                latest: entries.last,
                metrics: latestMetrics,
                minutesStale: minutesSinceLastReading,
                config: config
            )
        } else {
            lastError = result.errorMessage
            if entries.isEmpty { activeSource = .none }
        }
    }

    public func fetchFullHistory() async {
        if isLoading { return }
        isLoading = true
        defer { isLoading = false }
        let result = await client.fetchWithFailover(
            count: TelemetryClient.fullHistoryCount,
            primaryBase: config.primaryEndpoint,
            primaryMode: config.primaryMode,
            fallbackBase: config.effectiveFallbackURL,
            fallbackMode: config.fallbackMode
        )
        if !result.entries.isEmpty {
            entries = storage.mergeAndSave(
                current: entries,
                incoming: result.entries,
                retentionDays: config.sanitizedRetentionDays
            )
            activeSource = result.source
            lastFetchDate = Date()
            lastError = nil
            publishGlanceSnapshot()
        } else {
            lastError = result.errorMessage ?? "Full backfill failed"
        }
    }

    public func refreshBlocking() {
        Task { await refreshNow() }
    }

    // MARK: Import

    public func importJSON(from url: URL) -> Int {
        do {
            let data = try Data(contentsOf: url)
            let incoming = try JSONDecoder().decode([GlucoseEntry].self, from: data)
            let before = entries.count
            entries = storage.mergeAndSave(
                current: entries,
                incoming: incoming,
                retentionDays: config.sanitizedRetentionDays
            )
            publishGlanceSnapshot()
            return entries.count - before
        } catch {
            lastError = "Import failed: \(error.localizedDescription)"
            return 0
        }
    }

    public func saveConfiguration() {
        ConfigurationStore.save(config)
        publishGlanceSnapshot(force: true)
        // Re-prune on retention change.
        entries = storage.prune(entries, retentionDays: config.sanitizedRetentionDays)
        storage.saveEntries(entries, retentionDays: config.sanitizedRetentionDays)
    }

    // MARK: JugglucoNG mirror

    /// Replaces everything from the series' first reading on with the series
    /// (the mirror holds the sensor's full 1-minute history and is
    /// authoritative); older cached readings are kept.
    public func applyMirrorSeries(_ series: [GlucoseEntry]) {
        guard let first = series.first else { return }
        let previousLatest = entries.last?.date
        let older = entries.filter { $0.date < first.date - 30_000 }
        entries = storage.prune(older + series, retentionDays: config.sanitizedRetentionDays)
        _ = storage.saveEntries(entries, retentionDays: config.sanitizedRetentionDays)
        activeSource = .mirror
        lastFetchDate = Date()
        lastError = nil
        publishGlanceSnapshot()
        if entries.last?.date != previousLatest {
            AlertEngine.shared.evaluate(
                latest: entries.last,
                metrics: latestMetrics,
                minutesStale: minutesSinceLastReading,
                config: config
            )
        }
    }

    // MARK: Widgets

    /// Precompute the glance payload for the WidgetKit extension and poke it.
    /// The snapshot file is rewritten on every merge (cheap: LTTB-64 sparkline
    /// + 24h stats), but timelines are only reloaded when a new reading lands
    /// or display settings change — WidgetKit budgets reloads, and a reload on
    /// every 15 s poll would exhaust it.
    public func publishGlanceSnapshot(force: Bool = false) {
        GlanceSnapshotStore.write(.build(
            entries: entries,
            useMmol: config.useMmol,
            lowMmol: config.lowThreshold,
            highMmol: config.highThreshold,
            metrics: latestMetrics
        ))
        let key = entries.last?.date
        if force || key != lastWidgetReloadKey {
            lastWidgetReloadKey = key
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
}

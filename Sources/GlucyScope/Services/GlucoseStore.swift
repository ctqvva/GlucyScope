import Foundation
import Observation
import OSLog
import WidgetKit

// MARK: - GlucoseStore (observable state machine + gap-backfill timer)

@MainActor
@Observable
public final class GlucoseStore {
    public static let shared = GlucoseStore()

    public var entries: [GlucoseEntry] { mirrorEntries ?? cachedEntries }
    private var cachedEntries: [GlucoseEntry] = []
    private var mirrorEntries: [GlucoseEntry]?
    private var mirrorSensorID: String?
    private(set) var comparisonReadings: [GlanceSnapshot.SensorReading] = []
    private(set) var comparisonAsOf = Date()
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
    private var lastWidgetSensorReadings: [GlanceSnapshot.SensorReading] = []

    private init() {
        self.config = ConfigurationStore.load()
        self.cachedEntries = storage.loadEntries()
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

        let count = client.dynamicCount(existing: cachedEntries)
        let result = await client.fetchWithFailover(
            count: count,
            primaryBase: config.primaryEndpoint,
            primaryMode: config.primaryMode,
            fallbackBase: config.effectiveFallbackURL,
            fallbackMode: config.fallbackMode
        )
        // An in-flight HTTP poll may finish after a live mirror took over.
        if MirrorController.shared.isProvidingData { return }
        if !result.entries.isEmpty {
            cachedEntries = storage.mergeAndSave(
                current: cachedEntries,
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
            cachedEntries = storage.mergeAndSave(
                current: cachedEntries,
                incoming: result.entries,
                retentionDays: config.sanitizedRetentionDays
            )
            // Full backfill is still saved as HTTP history; it must not
            // replace the live sensor, even when requested in Workbench.
            guard mirrorEntries == nil else { return }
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
            let before = cachedEntries.count
            cachedEntries = storage.mergeAndSave(
                current: cachedEntries,
                incoming: incoming,
                retentionDays: config.sanitizedRetentionDays
            )
            publishGlanceSnapshot()
            return cachedEntries.count - before
        } catch {
            lastError = "Import failed: \(error.localizedDescription)"
            return 0
        }
    }

    public func saveConfiguration() {
        ConfigurationStore.save(config)
        publishGlanceSnapshot(force: true)
        // Re-prune on retention change.
        cachedEntries = storage.prune(cachedEntries, retentionDays: config.sanitizedRetentionDays)
        storage.saveEntries(cachedEntries, retentionDays: config.sanitizedRetentionDays)
        if let mirrorEntries {
            self.mirrorEntries = storage.prune(mirrorEntries, retentionDays: config.sanitizedRetentionDays)
        }
    }

    // MARK: JugglucoNG mirror

    /// The mirror already persists its per-sensor history in the Clone store.
    /// Keep the selected live series separate from imported and HTTP history
    /// so switching sensors never mixes trends or overwrites that cache.
    func applyMirrorSeries(_ series: [GlucoseEntry], sensorID: String, comparison: [GlanceSnapshot.SensorReading]) {
        guard !series.isEmpty else { return }
        let comparisonChanged = updateComparison(comparison)
        let previousLatest = entries.last?.date
        let changedSensor = mirrorSensorID != sensorID
        let pruned = storage.prune(series, retentionDays: config.sanitizedRetentionDays)
        guard changedSensor || mirrorEntries != pruned else {
            if comparisonChanged { publishGlanceSnapshot() }
            return
        }
        mirrorSensorID = sensorID
        mirrorEntries = pruned
        activeSource = .mirror
        if changedSensor { highlightedEntryID = nil }
        lastFetchDate = Date()
        lastError = nil
        publishGlanceSnapshot(force: changedSensor)
        if let latest = entries.last, previousLatest.map({ latest.date > $0 }) ?? true {
            AlertEngine.shared.evaluate(
                latest: latest,
                metrics: latestMetrics,
                minutesStale: minutesSinceLastReading,
                config: config
            )
        }
    }

    /// Drop only the presentation buffer. The Clone and HTTP histories stay on disk.
    func withdrawMirrorSeries(comparison: [GlanceSnapshot.SensorReading] = []) {
        let comparisonChanged = updateComparison(comparison)
        guard mirrorEntries != nil else {
            if comparisonChanged { publishGlanceSnapshot() }
            return
        }
        mirrorSensorID = nil
        mirrorEntries = nil
        activeSource = cachedEntries.isEmpty ? .none : .cache
        highlightedEntryID = nil
        publishGlanceSnapshot(force: true)
    }

    /// The mirror controller reloads at each freshness boundary, even if
    /// packets stop. Do not put an independent clock in the native label.
    private func updateComparison(_ readings: [GlanceSnapshot.SensorReading]) -> Bool {
        let now = Date()
        let changed = readings != comparisonReadings
        if changed || readings.contains(where: { $0.isStale(at: comparisonAsOf) != $0.isStale(at: now) }) {
            comparisonAsOf = now
        }
        if changed { comparisonReadings = readings }
        return changed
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
            metrics: latestMetrics,
            sensorReadings: comparisonReadings
        ))
        let key = entries.last?.date
        if force || key != lastWidgetReloadKey || comparisonReadings != lastWidgetSensorReadings {
            lastWidgetReloadKey = key
            lastWidgetSensorReadings = comparisonReadings
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
}

import Foundation

// MARK: - StorageManager (atomic JSON persistence + xbar migration)

public final class StorageManager: @unchecked Sendable {
    public static let shared = StorageManager()

    private let fileManager = FileManager.default

    public var appSupportDirectory: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("GlucyScope", isDirectory: true)
    }

    public var primaryFileURL: URL {
        appSupportDirectory.appendingPathComponent("glucose_history.json", isDirectory: false)
    }

    private init() {}

    public func ensureDirectory() {
        do {
            try fileManager.createDirectory(at: appSupportDirectory, withIntermediateDirectories: true)
        } catch {
            // Best effort; reads/writes will surface errors via fallback.
        }
    }

    // MARK: Load / save

    public func loadEntries() -> [GlucoseEntry] {
        ensureDirectory()
        migrateLegacyIfNeeded()
        guard fileManager.fileExists(atPath: primaryFileURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: primaryFileURL)
            guard !data.isEmpty else { return [] }
            let entries = try JSONDecoder().decode([GlucoseEntry].self, from: data)
            return entries.sorted { $0.date < $1.date }
        } catch {
            // Try tolerant decode: some legacy files wrap differently.
            return (try? loadTolerant()) ?? []
        }
    }

    private func loadTolerant() throws -> [GlucoseEntry] {
        let data = try Data(contentsOf: primaryFileURL)
        if let arr = try? JSONDecoder().decode([GlucoseEntry].self, from: data) {
            return arr.sorted { $0.date < $1.date }
        }
        // Legacy dict form {"history": [...]} — handle gracefully.
        struct Wrapper: Decodable { let history: [GlucoseEntry]?; let entries: [GlucoseEntry]? }
        if let w = try? JSONDecoder().decode(Wrapper.self, from: data) {
            return ((w.history ?? w.entries) ?? []).sorted { $0.date < $1.date }
        }
        return []
    }

    @discardableResult
    public func saveEntries(_ entries: [GlucoseEntry], retentionDays: Int = 32) -> Bool {
        ensureDirectory()
        let pruned = prune(entries, retentionDays: retentionDays)
        do {
            let data = try JSONEncoder().encode(pruned)
            try data.write(to: primaryFileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Merge new entries (dedupe by `date`), sort ascending, prune, persist.
    @discardableResult
    public func mergeAndSave(current: [GlucoseEntry], incoming: [GlucoseEntry], retentionDays: Int = 32) -> [GlucoseEntry] {
        var byDate = Dictionary(uniqueKeysWithValues: current.map { ($0.date, $0) })
        for e in incoming {
            byDate[e.date] = e
        }
        let merged = byDate.values.sorted { $0.date < $1.date }
        let pruned = prune(merged, retentionDays: retentionDays)
        saveEntries(pruned, retentionDays: retentionDays)
        return pruned
    }

    public func prune(_ entries: [GlucoseEntry], retentionDays: Int) -> [GlucoseEntry] {
        let days = min(90, max(7, retentionDays))
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        let cutoffMs = Int64(cutoff.timeIntervalSince1970 * 1000.0)
        return entries.filter { $0.date >= cutoffMs }.sorted { $0.date < $1.date }
    }

    // MARK: Legacy xbar migration

    public func migrateLegacyIfNeeded() {
        let primaryExists: Bool = {
            guard fileManager.fileExists(atPath: primaryFileURL.path) else { return false }
            guard let attrs = try? fileManager.attributesOfItem(atPath: primaryFileURL.path) else { return false }
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            return size > 4
        }()
        if primaryExists { return }

        let home = NSHomeDirectory()
        let candidates = [
            "/Users/ctqwa/Library/Application Support/xbar/plugins/glucose_widget/glucose_history.json",
            "/Users/ctqwa/Library/Application Support/xbar/plugins/glucose_history.json",
            (home as NSString).appendingPathComponent("Library/Application Support/xbar/plugins/glucose_widget/glucose_history.json"),
            (home as NSString).appendingPathComponent("Library/Application Support/xbar/plugins/glucose_history.json"),
        ]
        for path in candidates {
            guard fileManager.fileExists(atPath: path) else { continue }
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                guard !data.isEmpty else { continue }
                let legacy = try JSONDecoder().decode([GlucoseEntry].self, from: data)
                guard !legacy.isEmpty else { continue }
                ensureDirectory()
                let merged = mergeAndSave(current: [], incoming: legacy, retentionDays: 32)
                if !merged.isEmpty { return }
            } catch {
                continue
            }
        }
    }

    // MARK: Import / export helpers

    public func exportURL() -> URL? {
        // Export a timestamped copy to ~/Downloads for the Settings screen.
        let downloads = fileManager.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dest = downloads.appendingPathComponent("GlucyScope-export-\(stamp).json")
        do {
            ensureDirectory()
            guard fileManager.fileExists(atPath: primaryFileURL.path) else { return nil }
            try fileManager.copyItem(at: primaryFileURL, to: dest)
            return dest
        } catch {
            return nil
        }
    }
}

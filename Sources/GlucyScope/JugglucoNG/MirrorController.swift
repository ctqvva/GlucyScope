import Foundation
import Network
import Observation
import OSLog

// MARK: - Lanes

/// Which value of a JugglucoNG reading drives GlucyScope.
enum MirrorLane: String, CaseIterable, Codable, Identifiable, Sendable {
    case followPhone
    case auto
    case raw
    case autoCalibrated
    case rawCalibrated

    var id: String { rawValue }

    var title: String {
        switch self {
        case .followPhone: return "Same as phone"
        case .auto: return "Auto"
        case .raw: return "Raw"
        case .autoCalibrated: return "Auto · calibrated"
        case .rawCalibrated: return "Raw · calibrated"
        }
    }
}

/// Overrides are local to a paired phone and the full mirrored sensor identity.
struct MirrorLanePreferences: Sendable {
    let fallback: MirrorLane
    private(set) var overrides: [String: String]

    init(fallback: MirrorLane = .followPhone, overrides: [String: String] = [:]) {
        self.fallback = fallback
        self.overrides = overrides
    }

    private func key(pairing: UUID, sensorID: String) -> String { "\(pairing.uuidString)/\(sensorID)" }

    func lane(pairing: UUID, sensorID: String) -> MirrorLane {
        overrides[key(pairing: pairing, sensorID: sensorID)].flatMap(MirrorLane.init(rawValue:)) ?? fallback
    }

    mutating func set(_ lane: MirrorLane, pairing: UUID, sensorID: String) {
        overrides[key(pairing: pairing, sensorID: sensorID)] = lane.rawValue
    }
}

struct DiscoveredPhone: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let json: String
    let host: String?
    var kind: MirrorPairing.Kind { json.contains("\"ICElabel\"") ? .hybrid : .local }
}

// MARK: - MirrorController

@MainActor
@Observable
final class MirrorController {
    static let shared = MirrorController()

    private(set) var pairings: [MirrorPairing] = []
    private(set) var statuses: [UUID: MirrorLinkStatus] = [:]
    var settings: HybridNetworkSettings {
        didSet { MirrorPairingStore.saveSettings(settings); if settings != oldValue { restartAll() } }
    }

    private(set) var sensors: [MirrorSensor] = []
    private(set) var profiles: [String: CalibrationProfile] = [:]
    private(set) var liveTraces: [MirrorTrace] = []
    private(set) var selectedHistoryTraces: [MirrorTrace] = []
    private(set) var primaryTrace: MirrorTrace?
    private(set) var historyTrace: MirrorTrace?
    private(set) var historySensorName: String?
    private(set) var lastUpdate: Date?
    private(set) var latestReadingDate: Date?
    private(set) var discovered: [DiscoveredPhone] = []
    private(set) var advertisingPairing: MirrorPairing?

    private(set) var sensorSelection: MirrorSensorSelection {
        didSet { UserDefaults.standard.set(sensorSelection.names, forKey: "GlucyScope.mirror.sensors") }
    }
    private var displayedPairingID: UUID?
    private var lanePreferences: MirrorLanePreferences

    func lane(for sensor: MirrorSensor) -> MirrorLane {
        guard let displayedPairingID else { return lanePreferences.fallback }
        return lanePreferences.lane(pairing: displayedPairingID, sensorID: sensor.id)
    }

    func setLane(_ lane: MirrorLane, for sensor: MirrorSensor) {
        guard let displayedPairingID, sensors.contains(where: { $0.id == sensor.id }),
              lane != self.lane(for: sensor) else { return }
        lanePreferences.set(lane, pairing: displayedPairingID, sensorID: sensor.id)
        UserDefaults.standard.set(lanePreferences.overrides, forKey: "GlucyScope.mirror.sensorLanes")
        scheduleReload(immediate: true)
    }

    @ObservationIgnored private var connections: [UUID: MirrorConnection] = [:]
    @ObservationIgnored private var stores: [UUID: MirrorFileStore] = [:]
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var profilesByPairing: [UUID: [String: CalibrationProfile]] = [:]
    @ObservationIgnored private var expirationTask: Task<Void, Never>?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPathSignature = ""
    @ObservationIgnored private let log = Logger(subsystem: "com.glucyscope.app", category: "mirror")

    private init() {
        settings = MirrorPairingStore.loadSettings()
        let preferences = UserDefaults.standard
        let legacy = preferences.string(forKey: "GlucyScope.mirror.sensor").map { [$0] } ?? []
        sensorSelection = MirrorSensorSelection(names: preferences.stringArray(forKey: "GlucyScope.mirror.sensors") ?? legacy)
        // Preserve the old global choice for sensors that have no override yet.
        let fallback = preferences.string(forKey: "GlucyScope.mirror.lane")
            .flatMap(MirrorLane.init(rawValue:)) ?? .followPhone
        lanePreferences = MirrorLanePreferences(fallback: fallback, overrides:
            preferences.dictionary(forKey: "GlucyScope.mirror.sensorLanes") as? [String: String] ?? [:])
        pairings = MirrorPairingStore.load()
    }

    // MARK: Derived

    /// True while a mirror delivered a reading in the last 10 minutes.
    var isProvidingData: Bool {
        guard let latestReadingDate else { return false }
        return Date().timeIntervalSince(latestReadingDate) < MirrorTrace.freshnessInterval
    }

    var hasPairings: Bool { !pairings.isEmpty }

    var selectedSensor: MirrorSensor? { primaryTrace?.sensor }

    var historySensor: MirrorSensor? {
        sensors.first { $0.name == historySensorName }
    }

    var historySensors: [MirrorSensor] {
        let liveNames = Set(liveTraces.map(\.id))
        return sensors.filter { !liveNames.contains($0.name) }.reversed()
    }

    var selectableSensors: [MirrorSensor] {
        sensors.filter { !$0.finished || sensorSelection.names.contains($0.id) }.reversed()
    }

    func isChecked(_ sensor: MirrorSensor) -> Bool {
        sensorSelection.checked(sensor.id, automatic: primaryTrace?.id)
    }

    func toggleSensor(_ sensor: MirrorSensor) {
        sensorSelection.toggle(sensor.id, automatic: primaryTrace?.id)
        returnToLiveChart()
    }

    func useAutomaticSensor() {
        sensorSelection = MirrorSensorSelection()
        returnToLiveChart()
    }

    func returnToLiveChart() {
        historySensorName = nil
        historyTrace = nil
        scheduleReload(immediate: true)
    }

    func chooseHistorySensor(_ name: String) {
        historySensorName = name
        historyTrace = nil
        scheduleReload(immediate: true)
    }

    func sensorDisplayName(_ sensor: MirrorSensor) -> String {
        sensors.contains { $0.id != sensor.id && $0.displayName == sensor.displayName } ? sensor.name : sensor.displayName
    }

    func sensorLabel(_ sensor: MirrorSensor) -> String {
        var label = "\(sensorDisplayName(sensor)) · \(sensor.family)"
        if sensor.finished {
            label += " · ended"
        } else if liveTraces.contains(where: { $0.id == sensor.name }) {
            label += sensor.isCurrent ? " · phone current" : " · live"
        } else {
            label += sensor.isCurrent ? " · phone current, no recent readings" : " · no recent readings"
        }
        return label
    }

    var summary: String {
        guard let pairing = pairings.first(where: \.enabled) else { return "JugglucoNG not paired" }
        let status = statuses[pairing.id] ?? .idle
        if let sensor = selectedSensor { return "\(status.summary) · \(sensor.displayName)" }
        return status.summary
    }

    private nonisolated static func profile(for sensor: MirrorSensor, in profiles: [String: CalibrationProfile]) -> CalibrationProfile? {
        profiles[sensor.name] ?? profiles[sensor.displayName]
            ?? profiles.first { sensor.name.hasSuffix($0.key) || $0.key.hasSuffix(sensor.displayName) }?.value
    }

    func profile(for sensor: MirrorSensor) -> CalibrationProfile? {
        Self.profile(for: sensor, in: profiles)
    }

    // MARK: Lifecycle

    func start() {
        for pairing in pairings where pairing.enabled { connect(pairing) }
        startBrowsing()
        startPathMonitor()
        scheduleReload(immediate: true)
    }

    private func connect(_ pairing: MirrorPairing) {
        guard connections[pairing.id] == nil else { return }
        let store = stores[pairing.id] ?? MirrorFileStore(root: MirrorPairingStore.dataDirectory(for: pairing))
        stores[pairing.id] = store
        let id = pairing.id
        let status: @Sendable (MirrorLinkStatus) -> Void = { s in
            Task { @MainActor in MirrorController.shared.statusChanged(id, s) }
        }
        let events: @Sendable (MirrorEvent) async -> Void = { e in
            await MainActor.run { MirrorController.shared.handle(e, from: id) }
        }
        let connection: MirrorConnection
        switch pairing.kind {
        case .hybrid:
            connection = HybridMirrorConnection(pairing: pairing, settings: settings, store: store, status: status, events: events)
        case .local:
            connection = LocalMirrorConnection(pairing: pairing, store: store, status: status, events: events)
        }
        connections[pairing.id] = connection
        connection.start()
    }

    private func disconnect(_ id: UUID) {
        connections.removeValue(forKey: id)?.stop()
        statuses[id] = .idle
    }

    private func restartAll() {
        for id in Array(connections.keys) { disconnect(id) }
        for pairing in pairings where pairing.enabled { connect(pairing) }
    }

    private func statusChanged(_ id: UUID, _ status: MirrorLinkStatus) {
        statuses[id] = status
    }

    private func handle(_ event: MirrorEvent, from id: UUID) {
        switch event {
        case .handshakeCompleted:
            markSynced(id, kind: .local)
            if advertisingPairing?.id == id { stopAdvertising() }
        case .upToDate:
            markSynced(id, kind: .hybrid)
            scheduleReload(immediate: true)
        case .calibrationProfile(let serial, let json):
            if let p = CalibrationProfile(json: json) { profilesByPairing[id, default: [:]][serial] = p }
            scheduleReload(immediate: false)
        case .glucose, .devicesReset:
            scheduleReload(immediate: true)
        case .filesChanged(let paths):
            if paths.contains(where: { $0.hasPrefix("sensors/") }) { scheduleReload(immediate: false) }
        }
    }

    private func markSynced(_ id: UUID, kind: MirrorPairing.Kind) {
        guard let i = pairings.firstIndex(where: { $0.id == id && $0.kind == kind }),
              !pairings[i].hasSynced else { return }
        pairings[i].hasSynced = true
        MirrorPairingStore.save(pairings)
    }

    // MARK: Pairing management

    /// Creates a Hybrid pairing and makes it visible to nearby JugglucoNG phones.
    func pairNewPhone() {
        let macName = Host.current().localizedName ?? "Mac"
        let pairing = MirrorPairing.newHybrid(macName: macName)
        pairings.append(pairing)
        MirrorPairingStore.save(pairings)
        connect(pairing)
        advertise(pairing)
    }

    func addDiscovered(_ phone: DiscoveredPhone) {
        guard var pairing = MirrorPairing.parse(json: phone.json, name: phone.name, resolvedHost: phone.host) else { return }
        if pairing.kind == .hybrid, pairings.contains(where: { $0.iceLabel == pairing.iceLabel }) { return }
        if pairing.kind == .local, let existing = pairings.firstIndex(where: { $0.kind == .local && $0.label == pairing.label && $0.password == pairing.password }) {
            pairing.id = pairings[existing].id
            pairings[existing].hosts = pairing.hosts
            MirrorPairingStore.save(pairings)
            disconnect(pairing.id)
            connect(pairings[existing])
            return
        }
        pairings.append(pairing)
        MirrorPairingStore.save(pairings)
        connect(pairing)
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let i = pairings.firstIndex(where: { $0.id == id }) else { return }
        pairings[i].enabled = enabled
        MirrorPairingStore.save(pairings)
        if enabled { connect(pairings[i]) } else { disconnect(id) }
        scheduleReload(immediate: true)
    }

    func rename(_ id: UUID, to name: String) {
        guard let i = pairings.firstIndex(where: { $0.id == id }) else { return }
        pairings[i].name = name
        MirrorPairingStore.save(pairings)
    }

    func remove(_ id: UUID) {
        guard let i = pairings.firstIndex(where: { $0.id == id }) else { return }
        disconnect(id)
        if advertisingPairing?.id == id { stopAdvertising() }
        let pairing = pairings.remove(at: i)
        stores.removeValue(forKey: id)
        profilesByPairing.removeValue(forKey: id)
        MirrorPairingStore.save(pairings)
        MirrorPairingStore.remove(pairing)
        scheduleReload(immediate: true)
    }

    func advertise(_ pairing: MirrorPairing) {
        stopAdvertising()
        let macName = Host.current().localizedName ?? "Mac"
        let json = pairing.advertisedJSON
        var txt = NWTXTRecord()
        let chunks = stride(from: 0, to: json.count, by: 250).map {
            String(json.dropFirst($0).prefix(250))
        }
        for (i, chunk) in chunks.enumerated() { txt["j\(i)"] = chunk }
        txt["jn"] = String(chunks.count)
        do {
            let l = try NWListener(using: .tcp)
            l.service = NWListener.Service(name: String("JugglucoNG-GlucyScope on \(macName)".prefix(63)),
                                           type: "_jugglucong._tcp", txtRecord: txt)
            l.newConnectionHandler = { $0.cancel() }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    Task { @MainActor in
                        self?.log.error("Bonjour advertise failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
            l.start(queue: .main)
            listener = l
            advertisingPairing = pairing
        } catch {
            log.error("Bonjour listener: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stopAdvertising() {
        listener?.cancel()
        listener = nil
        advertisingPairing = nil
    }

    // MARK: Discovery (JugglucoNG "Broadcast on Network")

    private func startBrowsing() {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_jugglucong._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { results, _ in
            var phones: [DiscoveredPhone] = []
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint,
                      !name.hasPrefix("JugglucoNG-GlucyScope"),
                      case .bonjour(let txt) = result.metadata else { continue }
                let count = Int(txt["jn"] ?? "") ?? 0
                let json = (0..<count).map { txt["j\($0)"] ?? "" }.joined()
                guard !json.isEmpty else { continue }
                phones.append(DiscoveredPhone(name: String(name.dropFirst(name.hasPrefix("JugglucoNG-") ? 11 : 0)),
                                              json: json, host: nil))
            }
            Task { @MainActor in MirrorController.shared.discovered = phones }
        }
        b.start(queue: .main)
        browser = b
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let signature = path.availableInterfaces.map(\.name).joined(separator: ",") + "|\(path.status)"
            Task { @MainActor in MirrorController.shared.pathChanged(signature) }
        }
        monitor.start(queue: .main)
        pathMonitor = monitor
    }

    private func pathChanged(_ signature: String) {
        defer { lastPathSignature = signature }
        guard !lastPathSignature.isEmpty, signature != lastPathSignature else { return }
        for connection in connections.values {
            (connection as? HybridMirrorConnection)?.networkChanged()
        }
    }

    // MARK: Data → GlucoseStore

    func scheduleReload(immediate: Bool) {
        reloadTask?.cancel()
        reloadTask = Task { @MainActor in
            if !immediate { try? await Task.sleep(nanoseconds: 400_000_000) }
            guard !Task.isCancelled else { return }
            await reload()
        }
    }

    private func reload() async {
        expirationTask?.cancel()
        guard let pairing = pairings.first(where: { $0.enabled && stores[$0.id] != nil }),
              let store = stores[pairing.id] else {
            displayedPairingID = nil
            sensors = []
            profiles = [:]
            liveTraces = []
            selectedHistoryTraces = []
            primaryTrace = nil
            historyTrace = nil
            historySensorName = nil
            latestReadingDate = nil
            GlucoseStore.shared.withdrawMirrorSeries()
            return
        }
        let lanePreferences = self.lanePreferences
        let historyName = historySensorName
        let selection = sensorSelection
        let liveProfiles = profilesByPairing[pairing.id] ?? [:]
        let loaded = await Task.detached {
            let list = MirrorSensorData.sensors(in: store)
            var found: [String: CalibrationProfile] = [:]
            if let dir = store.url(for: "mirror/calibration"),
               let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                for file in files where file.hasSuffix(".json") {
                    if let bytes = store.contents("mirror/calibration/\(file)"),
                       let profile = CalibrationProfile(json: String(decoding: bytes, as: UTF8.self)) {
                        found[String(file.dropLast(5))] = profile
                    }
                }
            }
            found.merge(liveProfiles) { _, live in live }
            // Finished sensors are only read on request, never used for the live feed.
            let traces = list.reversed().compactMap { sensor -> MirrorTrace? in
                guard !sensor.finished || sensor.name == historyName || selection.names.contains(sensor.id) else { return nil }
                let lane = lanePreferences.lane(pairing: pairing.id, sensorID: sensor.id)
                let entries = Self.series(MirrorSensorData.readings(for: sensor, in: store),
                                          sensor: sensor, lane: lane, profile: Self.profile(for: sensor, in: found))
                return MirrorTrace(sensor: sensor, entries: entries)
            }
            return (list, found, traces)
        }.value
        guard !Task.isCancelled else { return }

        displayedPairingID = pairing.id
        sensors = loaded.0
        profiles = loaded.1
        let now = Date()
        liveTraces = loaded.2.filter { $0.isLive(at: now) }
        let selected = selection.names.count > 1 ? selection.traces(from: loaded.2) : []
        if selectedHistoryTraces != selected { selectedHistoryTraces = selected }
        primaryTrace = selection.primary(in: liveTraces)
        let comparisonReadings = selection.glanceTraces(from: loaded.2, at: now).map { trace in
            GlanceSnapshot.SensorReading(id: trace.id, label: sensorDisplayName(trace.sensor), family: trace.sensor.family,
                                         latest: GlanceSnapshot.latest(in: trace.entries), ended: trace.sensor.finished,
                                         isPrimary: trace.id == primaryTrace?.id)
        }
        historyTrace = loaded.2.first { $0.id == historyName }
        if historyTrace == nil { historySensorName = nil }
        latestReadingDate = primaryTrace?.entries.last?.timestamp

        if let primaryTrace {
            lastUpdate = now
            GlucoseStore.shared.applyMirrorSeries(primaryTrace.entries, sensorID: "\(pairing.id)/\(primaryTrace.id)",
                                                comparison: comparisonReadings)
        } else {
            GlucoseStore.shared.withdrawMirrorSeries(comparison: comparisonReadings)
        }

        // A vanished stream should stop displaying even if no more Clone events arrive.
        if let earliest = liveTraces.compactMap({ $0.entries.last?.timestamp }).min() {
            let delay = max(0.1, earliest.addingTimeInterval(MirrorTrace.freshnessInterval).timeIntervalSinceNow)
            expirationTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.scheduleReload(immediate: true)
            }
        }
    }

    /// Resolves the lane for every reading, the way JugglucoNG's display does:
    /// a raw-primary view falls back to auto where raw is missing.
    nonisolated static func series(_ readings: [MirrorReading], sensor: MirrorSensor, lane: MirrorLane,
                                   profile: CalibrationProfile?) -> [GlucoseEntry] {
        let rawPrimary: Bool
        let calibrate: Bool
        switch lane {
        case .followPhone:
            rawPrimary = sensor.viewMode == 1 || sensor.viewMode == 3
            calibrate = true
        case .auto: rawPrimary = false; calibrate = false
        case .raw: rawPrimary = true; calibrate = false
        case .autoCalibrated: rawPrimary = false; calibrate = true
        case .rawCalibrated: rawPrimary = true; calibrate = true
        }
        let rawLane = calibrate ? profile.flatMap { LaneCalibrator(profile: $0, raw: true) } : nil
        let autoLane = calibrate ? profile.flatMap { LaneCalibrator(profile: $0, raw: false) } : nil
        return readings.compactMap { r in
            let ms = r.time * 1000
            var value: Double?
            if rawPrimary, let raw = r.rawMgdl {
                value = rawLane?.calibrate(mgdl: raw, timestampMs: ms) ?? raw
            } else if let auto = r.autoMgdl {
                value = autoLane?.calibrate(mgdl: auto, timestampMs: ms) ?? auto
            }
            guard let value, value > 0 else { return nil }
            return GlucoseEntry(date: ms, sgv: (value * 10).rounded() / 10)
        }
    }
}

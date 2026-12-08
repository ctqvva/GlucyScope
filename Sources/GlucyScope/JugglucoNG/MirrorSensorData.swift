import Foundation

// MARK: - Mirrored sensor data (JugglucoNG on-disk formats)
//
// sensors/sensors.dat   32-byte infoblock {last,current,markold,start,version}
//                       followed by 32-byte `sensor` records (sensoren.hpp)
// sensors/<name>/polls.dat     ScanData[]: t u32, id i32, g i32 (mg/dL),
//                              tr i32, ch f32 — the sensor's own ("auto") lane
// sensors/<name>/rawpolls.dat  RawData[]: u16 raw in mmol/L × 10, index-aligned
//                              with polls.dat — the raw lane
// sensors/<name>/info.dat      SensorGlucoseData::Info (offsets measured from
//                              the JugglucoNG header with the compiler)

struct MirrorSensor: Identifiable, Hashable, Sendable {
    var id: String { name }
    let index: Int
    let name: String            // full name, also the directory name
    let displayName: String     // JugglucoNG's short sensor name
    let startTime: Date?
    let endTime: Date?
    let finished: Bool
    let family: String
    /// JugglucoNG per-sensor view mode: 0 Auto, 1 Raw, 2 Auto+Raw, 3 Raw+Auto.
    let viewMode: Int
    let isCurrent: Bool
}

struct MirrorReading: Hashable, Sendable {
    let time: Int64        // epoch seconds
    let autoMgdl: Double?  // sensor algorithm value
    let rawMgdl: Double?   // raw lane
}

/// A chart trace belongs to exactly one physical sensor.
struct MirrorTrace: Identifiable, Equatable, Sendable {
    var id: String { sensor.name }
    let sensor: MirrorSensor
    let entries: [GlucoseEntry]

    static let freshnessInterval = GlanceSnapshot.staleInterval

    func isLive(at now: Date) -> Bool {
        guard !sensor.finished, let latest = entries.last?.timestamp else { return false }
        let age = now.timeIntervalSince(latest)
        // Allow a little clock skew, but don't treat a bogus future date as live.
        return age >= -60 && age < Self.freshnessInterval
    }

    /// The phone's current flag is only a preference, not evidence of fresh readings.
    static func primary(in live: [MirrorTrace], preferredName: String?) -> MirrorTrace? {
        live.first { $0.id == preferredName }
            ?? live.first { $0.sensor.isCurrent }
            ?? live.first
    }

    /// Break the comparison line across gaps rather than drawing fake readings.
    static func segments(_ entries: [GlucoseEntry]) -> [[GlucoseEntry]] {
        var segments: [[GlucoseEntry]] = []
        for entry in entries {
            if let last = segments.last?.last, entry.date - last.date <= 15 * 60_000 {
                segments[segments.count - 1].append(entry)
            } else {
                segments.append([entry])
            }
        }
        return segments
    }
}

/// Empty preferences mean one automatically selected sensor, not all sensors.
struct MirrorSensorSelection: Equatable, Sendable {
    private(set) var names: [String]

    init(names: [String] = []) {
        var seen = Set<String>()
        self.names = names.filter { seen.insert($0).inserted }
    }

    var isAutomatic: Bool { names.isEmpty }

    func checked(_ name: String, automatic: String?) -> Bool {
        isAutomatic ? name == automatic : names.contains(name)
    }

    mutating func toggle(_ name: String, automatic: String?) {
        if isAutomatic, let automatic {
            guard automatic != name else { return } // can't uncheck the only automatic reading
            names = [automatic]
        }
        if let index = names.firstIndex(of: name) { names.remove(at: index) }
        else { names.append(name) }
    }

    func primary(in live: [MirrorTrace]) -> MirrorTrace? {
        names.lazy.compactMap { name in live.first { $0.id == name } }.first
            ?? MirrorTrace.primary(in: live, preferredName: nil)
    }

    func traces(from available: [MirrorTrace]) -> [MirrorTrace] {
        names.compactMap { name in available.first { $0.id == name } }
    }

    /// The regular glance shows the single fresh primary. Explicit stale
    /// choices and multiple choices need a sensor-attributed readout instead.
    func glanceTraces(from available: [MirrorTrace], at now: Date) -> [MirrorTrace] {
        let checked = traces(from: available)
        if checked.count > 1 || checked.first.map({ !$0.isLive(at: now) }) == true {
            return checked
        }
        return []
    }

    func comparisonTraces(in live: [MirrorTrace], primaryID: String?) -> [MirrorTrace] {
        guard names.count > 1 else { return [] }
        return traces(from: live).filter { $0.id != primaryID }
    }
}

enum MirrorSensorData {
    static let mmolFactor = 18.0182

    // info.dat offsets (sizeof(Info) == 3632)
    private enum InfoOffset {
        static let startTime = 0
        static let dexcomByte = 26          // bit 0x80
        static let sibionicsByte = 27       // bit 0x80
        static let familyByte = 95          // managedFamily 0x07, aidex 0x08, accuChek 0x40
        static let airByte = 117            // air 0x01, managedFamilyHigh 0x02
        static let viewMode = 2380
        static let minimumSize = 2384
    }

    static func sensors(in store: MirrorFileStore) -> [MirrorSensor] {
        guard let bytes = store.contents("sensors/sensors.dat"), bytes.count >= 64 else { return [] }
        let last = Int(bytes.i32(0))
        let current = Int(bytes.i32(4))
        var result: [MirrorSensor] = []
        let capacity = bytes.count / 32 - 1
        guard last >= 0 else { return [] }
        for index in 0...min(last, capacity - 1) {
            let base = 32 + index * 32
            let start = bytes.u32(base)
            let end = bytes.u32(base + 4)
            let name = bytes.cString(base + 8, maxLength: 17)
            guard !name.isEmpty, start > 0 else { continue }
            let flags = bytes[base + 26]
            let finishedCode = flags & 0x7F
            let info = store.contents("sensors/\(name)/info.dat")
            result.append(MirrorSensor(
                index: index,
                name: name,
                displayName: shortName(name),
                startTime: Date(timeIntervalSince1970: TimeInterval(start)),
                endTime: end > 0 ? Date(timeIntervalSince1970: TimeInterval(end)) : nil,
                finished: finishedCode != 0,
                family: family(info: info, name: name),
                viewMode: viewMode(info: info),
                isCurrent: index == current
            ))
        }
        return result
    }

    static func readings(for sensor: MirrorSensor, in store: MirrorFileStore, since: Int64 = 0) -> [MirrorReading] {
        guard let polls = store.contents("sensors/\(sensor.name)/polls.dat") else { return [] }
        let raws = store.contents("sensors/\(sensor.name)/rawpolls.dat") ?? []
        let count = polls.count / 20
        var out: [MirrorReading] = []
        out.reserveCapacity(count)
        var lastTime: Int64 = 0
        for i in 0..<count {
            let at = i * 20
            let t = polls.u32(at)
            guard t > 1_598_911_200, t < 2_145_909_600, Int64(t) >= since else { continue }
            let g = polls.i32(at + 8)
            let raw = raws.count >= (i + 1) * 2 ? raws.u16(i * 2) : 0
            let auto: Double? = (g > 0 && g < 552) ? Double(g) : nil
            let rawMgdl: Double? = raw > 0 ? Double(raw) * mmolFactor / 10.0 : nil
            guard auto != nil || rawMgdl != nil else { continue }
            let time = Int64(t)
            if time <= lastTime, let previous = out.last, previous.time == time { out.removeLast() }
            out.append(MirrorReading(time: time, autoMgdl: auto, rawMgdl: rawMgdl))
            lastTime = max(lastTime, time)
        }
        return out.sorted { $0.time < $1.time }
    }

    static func shortName(_ name: String) -> String {
        var short = name
        if !(name.hasPrefix("X-")) && name.count > 5 { short = String(name.dropFirst(5)) }
        if short.hasPrefix("XX") { short = String(short.dropFirst(2)) }
        return short
    }

    private static func viewMode(info: [UInt8]?) -> Int {
        guard let info, info.count >= InfoOffset.minimumSize else { return 0 }
        let mode = Int(info.u32(InfoOffset.viewMode))
        return (0...3).contains(mode) ? mode : 0
    }

    private static func family(info: [UInt8]?, name: String) -> String {
        guard let info, info.count > InfoOffset.airByte else { return "Libre" }
        if info[InfoOffset.sibionicsByte] & 0x80 != 0 { return "Sibionics" }
        if info[InfoOffset.dexcomByte] & 0x80 != 0 { return "Dexcom" }
        if info[InfoOffset.familyByte] & 0x08 != 0 { return "AiDEX" }
        if info[InfoOffset.familyByte] & 0x40 != 0 { return "Accu-Chek" }
        if info[InfoOffset.airByte] & 0x01 != 0 { return "CareSens Air" }
        // ManagedSensorUiFamily.nativeCode (low 3 bits + managedFamilyHigh).
        let managed = Int(info[InfoOffset.familyByte] & 0x07) | (Int(info[InfoOffset.airByte] & 0x02) << 2)
        let managedNames = [1: "MQ", 2: "AiDEX", 3: "iCan", 4: "Anytime", 5: "Ottai",
                            6: "Sibionics", 7: "Nightscout", 8: "Medtrum"]
        if let managedName = managedNames[managed] { return managedName }
        return name.hasPrefix("X-") ? "Libre 3" : "Libre"
    }
}

import XCTest
@testable import GlucyScope

final class MirrorMultiSensorTests: XCTestCase {
    private let epoch: Int64 = 1_800_000_000

    func testRealMirrorFilesKeepSameTimestampAndShortNameSeparate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = MirrorFileStore(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let names = ["11111SAME", "22222SAME", "33333ENDED"]
        var index = [UInt8](repeating: 0, count: 32 * (names.count + 1))
        put(2, at: 0, into: &index)
        put(1, at: 4, into: &index)
        for (i, name) in names.enumerated() {
            let at = 32 * (i + 1)
            put(UInt32(epoch - 86400), at: at, into: &index)
            index.replaceSubrange((at + 8)..<(at + 8 + name.utf8.count), with: name.utf8)
            index[at + 26] = i == 2 ? 1 : 0
            var polls = [UInt8](repeating: 0, count: 40)
            for record in 0..<2 {
                put(UInt32(epoch - 60 + Int64(record) * 60), at: record * 20, into: &polls)
                put(UInt32(100 + i * 20 + record), at: record * 20 + 8, into: &polls)
            }
            XCTAssertTrue(store.writeOnce("sensors/\(name)/polls.dat", segments: [(0, polls[...])]))
        }
        XCTAssertTrue(store.writeOnce("sensors/sensors.dat", segments: [(0, index[...])]))

        let traces = MirrorSensorData.sensors(in: store).map { sensor in
            MirrorTrace(sensor: sensor, entries: MirrorController.series(
                MirrorSensorData.readings(for: sensor, in: store), sensor: sensor, lane: .followPhone, profile: nil
            ))
        }
        XCTAssertEqual(traces[0].sensor.displayName, traces[1].sensor.displayName)
        XCTAssertNotEqual(traces[0].id, traces[1].id)
        XCTAssertEqual(traces[0].entries.map(\.date), traces[1].entries.map(\.date))
        XCTAssertEqual(traces[0].entries.map(\.sgv), [100, 101])
        XCTAssertEqual(traces[1].entries.map(\.sgv), [120, 121])

        let now = Date(timeIntervalSince1970: Double(epoch))
        let live = traces.filter { $0.isLive(at: now) }
        XCTAssertEqual(live.map(\.id), Array(names.prefix(2)))
        XCTAssertEqual(MirrorTrace.primary(in: live, preferredName: nil)?.id, names[1])
        XCTAssertEqual(MirrorTrace.primary(in: live, preferredName: names[0])?.id, names[0])
        XCTAssertEqual(MirrorTrace.primary(in: live, preferredName: names[2])?.id, names[1])
        XCTAssertEqual(traces[2].entries.count, 2, "Ended readings remain available to history")
        XCTAssertTrue(traces.filter { $0.isLive(at: now.addingTimeInterval(601)) }.isEmpty)
    }

    func testFreshSecondaryTakesOverFromStalePhoneCurrent() {
        let now = Date(timeIntervalSince1970: Double(epoch))
        let stale = trace("phone-current", current: true, offset: -600)
        let fresh = trace("other", current: false, offset: -299)
        let future = trace("future", current: false, offset: 61)
        let live = [stale, fresh, future].filter { $0.isLive(at: now) }
        XCTAssertEqual(live.map(\.id), ["other"])
        XCTAssertEqual(MirrorTrace.primary(in: live, preferredName: stale.id)?.id, "other")
        XCTAssertNil(MirrorTrace.primary(in: [], preferredName: stale.id))
    }

    func testComparisonDoesNotBridgeLongGaps() {
        let entries = [0, 60_000, 360_000, 1_280_000, 1_340_000].map {
            GlucoseEntry(date: Int64($0), sgv: 110)
        }
        XCTAssertEqual(Downsampler.contiguousSegments(entries).map(\.count), [3, 2])
    }

    private func trace(_ name: String, current: Bool, offset: Int64) -> MirrorTrace {
        MirrorTrace(sensor: MirrorSensor(index: 0, name: name, displayName: name, startTime: nil, endTime: nil,
                                         finished: false, family: "Test", viewMode: 0, isCurrent: current),
                    entries: [GlucoseEntry(date: (epoch + offset) * 1000, sgv: 100)])
    }

    private func put(_ number: UInt32, at offset: Int, into bytes: inout [UInt8]) {
        for i in 0..<4 { bytes[offset + i] = UInt8(truncatingIfNeeded: number >> (8 * i)) }
    }
}

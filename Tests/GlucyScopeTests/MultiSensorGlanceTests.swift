import SwiftUI
import XCTest
@testable import GlucyScope

final class MultiSensorGlanceTests: XCTestCase {
    func testCheckingSecondSensorKeepsTheAutomaticSensorAndUncheckingRestoresOne() {
        var selection = MirrorSensorSelection()
        XCTAssertTrue(selection.checked("A", automatic: "A"))
        selection.toggle("A", automatic: "A")
        XCTAssertTrue(selection.isAutomatic)
        selection.toggle("B", automatic: "A")
        XCTAssertEqual(selection.names, ["A", "B"])
        XCTAssertTrue(selection.checked("A", automatic: nil))
        XCTAssertTrue(selection.checked("B", automatic: nil))
        selection.toggle("A", automatic: "A")
        XCTAssertEqual(selection.names, ["B"])
        selection.toggle("B", automatic: "B")
        XCTAssertTrue(selection.isAutomatic)
    }

    func testSelectionKeepsTwoOrderedReadingsAndPrimaryHasSingleFallback() {
        let now = Date()
        let stale = trace("A", current: true, offset: -610, now: now)
        let fresh = trace("B", current: false, offset: -10, now: now)
        let other = trace("C", current: false, offset: -20, now: now)
        let selection = MirrorSensorSelection(names: ["A", "B", "A"])
        XCTAssertEqual(selection.traces(from: [fresh, other, stale]).map(\.id), ["A", "B"])
        XCTAssertEqual(selection.primary(in: [other, fresh])?.id, "B")
        XCTAssertEqual(MirrorSensorSelection(names: ["A"]).primary(in: [other, fresh])?.id, "C")
        XCTAssertTrue(MirrorSensorSelection().traces(from: [other, fresh]).isEmpty)
    }

    func testSingleCheckedStaleStaysVisibleWithoutOverlayingTheUncheckedFallback() {
        let now = Date()
        let stale = trace("A", current: true, offset: -610, now: now)
        let fresh = trace("B", current: false, offset: -10, now: now)
        let selected = MirrorSensorSelection(names: ["A"])
        XCTAssertEqual(selected.primary(in: [fresh])?.id, "B")
        XCTAssertEqual(selected.glanceTraces(from: [stale, fresh], at: now).map(\.id), ["A"])
        XCTAssertTrue(selected.comparisonTraces(in: [fresh], primaryID: "B").isEmpty)
        XCTAssertTrue(MirrorSensorSelection(names: ["B"]).glanceTraces(from: [stale, fresh], at: now).isEmpty)
        XCTAssertTrue(MirrorSensorSelection().comparisonTraces(in: [stale, fresh], primaryID: "A").isEmpty)
        XCTAssertEqual(MirrorSensorSelection(names: ["A", "B"]).comparisonTraces(in: [stale, fresh], primaryID: "A").map(\.id), ["B"])
    }

    func testWidgetPayloadBackwardsCompatibilityAndEachSensorStalesAtItsOwnDeadline() throws {
        let now = Date()
        let readings = [reading("A", mgdl: 105, age: 30, now: now), reading("B", mgdl: 155, age: 540, now: now)]
        let snapshot = GlanceSnapshot.build(entries: [], useMmol: false, lowMmol: 3.4, highMmol: 8.9, sensorReadings: readings)
        let decoded = try JSONDecoder().decode(GlanceSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(readings, decoded.sensorReadings)
        XCTAssertEqual(decoded.sensorReadings?.map { $0.latest?.sgv }, [105, 155])
        for sensor in readings { XCTAssertTrue(decoded.timelineDates(from: now).contains(try XCTUnwrap(sensor.staleAt))) }
        let shortly = now.addingTimeInterval(61)
        XCTAssertFalse(readings[0].isStale(at: shortly))
        XCTAssertTrue(readings[1].isStale(at: shortly))
        let legacy = GlanceSnapshot.build(entries: [], useMmol: true, lowMmol: 3.4, highMmol: 8.9)
        let single = try JSONDecoder().decode(GlanceSnapshot.self, from: JSONEncoder().encode(legacy))
        XCTAssertNil(single.sensorReadings)
        let explicitStale = GlanceSnapshot.build(entries: [], useMmol: false, lowMmol: 3.4, highMmol: 8.9,
                                                 sensorReadings: [readings[1]])
        XCTAssertEqual(explicitStale.sensorReadings?.count, 1)
    }

    @MainActor
    func testRendersActualMenuLabelWithFreshAndStaleValues() throws {
        let now = Date()
        let fresh = reading("AiDEX", mgdl: 105, age: 30, now: now)
        let stale = reading("iCan", mgdl: 155, age: 610, now: now)
        func width(_ readings: [GlanceSnapshot.SensorReading]) throws -> Int {
            let renderer = ImageRenderer(content: MenuSensorValues(readings: readings, useMmol: false, now: now))
            renderer.scale = 2
            return try XCTUnwrap(renderer.cgImage).width
        }
        let dual = MenuSensorValues(readings: [fresh, stale], useMmol: false, now: now)
        XCTAssertEqual(dual.statusText, "105 →  155 ◷")
        XCTAssertGreaterThan(try width([fresh, stale]), try width([fresh]) + 25)
    }

    func testReadingsListAlignsByMinuteWithoutFillingMissingSensors() {
        let now = Date(timeIntervalSince1970: 120_000)
        func history(_ name: String, seconds: [Int64]) -> MirrorTrace {
            let base = trace(name, current: name == "A", offset: 0, now: now)
            let newest = base.entries[0].date
            return MirrorTrace(sensor: base.sensor, entries: seconds.map { GlucoseEntry(date: newest + $0 * 1000, sgv: 100) })
        }
        let traces = [history("A", seconds: [3, 10, 64, 130]), history("B", seconds: [25, 135])]
        let rows = ReadingStreamRow.aligned(traces, fiveMinute: false)
        XCTAssertEqual(rows.map { $0.readings.map { $0?.sensor?.id } },
                       [["A", "B"], ["A", nil], ["A", "B"], ["A", nil]])
        XCTAssertEqual(Set(rows.map(\.id)).count, 4)
        XCTAssertNotEqual(rows[0].readings[0]?.entry.date, rows[0].readings[1]?.entry.date)
        let grouped = ReadingStreamRow.aligned(traces, fiveMinute: true)
        XCTAssertEqual(grouped.count, 1)
        XCTAssertEqual(grouped[0].readings.map { $0?.entry.date },
                       traces.map { $0.entries.last?.date })
    }

    private func reading(_ name: String, mgdl: Double, age: Double, now: Date) -> GlanceSnapshot.SensorReading {
        GlanceSnapshot.SensorReading(id: name, label: name, family: name,
            latest: .init(date: Int64(now.addingTimeInterval(-age).timeIntervalSince1970 * 1000),
                          sgv: mgdl, arrow: "→", trendName: "Flat", delta5mMgdl: 0), ended: false)
    }

    private func trace(_ name: String, current: Bool, offset: Double, now: Date) -> MirrorTrace {
        MirrorTrace(sensor: MirrorSensor(index: 0, name: name, displayName: name, startTime: nil, endTime: nil,
                                         finished: false, family: "Test", viewMode: 0, isCurrent: current),
                    entries: [GlucoseEntry(date: Int64(now.addingTimeInterval(offset).timeIntervalSince1970 * 1000), sgv: 100)])
    }
}

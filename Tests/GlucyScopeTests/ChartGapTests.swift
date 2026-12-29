import XCTest
@testable import GlucyScope

final class ChartGapTests: XCTestCase {
    func testRealGapsSplitBothSidesAndKeepAnIsolatedReading() {
        let minutes = [0, 15, 31, 180, 183]
        let entries = minutes.map { GlucoseEntry(date: Int64($0) * 60_000, sgv: 112) }
        let samples = Downsampler.chartSamples(entries, threshold: 360)
        XCTAssertEqual(samples.map(\.entry), entries)
        XCTAssertEqual(samples.map(\.segmentStart), [0, 0, 31, 180, 180].map { Int64($0) * 60_000 })
        XCTAssertEqual(samples.filter(\.isolated).map(\.entry), [entries[2]])
    }

    func testLTTBDoesNotTurnAContinuousDayIntoIsolatedDots() {
        let entries = (0..<1440).map { GlucoseEntry(date: Int64($0) * 60_000, sgv: $0 == 810 ? 187 : 105) }
        let samples = Downsampler.chartSamples(entries, threshold: 12)
        XCTAssertLessThan(samples.count, 20)
        XCTAssertEqual(Set(samples.map(\.segmentStart)), [0])
        XCTAssertFalse(samples.contains(where: \.isolated))
        XCTAssertEqual(samples.first?.entry, entries.first)
        XCTAssertEqual(samples.last?.entry, entries.last)
        XCTAssertTrue(samples.contains { $0.entry == entries[810] })
    }
}

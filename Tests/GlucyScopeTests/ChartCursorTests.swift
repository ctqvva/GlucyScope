import XCTest
@testable import GlucyScope

final class ChartCursorTests: XCTestCase {
    func testCursorUsesEachSensorsOwnSampleAndTrend() throws {
        let main = [entry(60, 110), entry(120, 120), entry(180, 130)]
        let peer = [entry(30, 120), entry(150, 100)]
        let cursor = try XCTUnwrap(ChartCursor(date: main[1].timestamp, primary: main,
                                               peers: [trace(peer)], domain: time(0)...time(240)))
        XCTAssertEqual(cursor.timestamp, main[1].timestamp)
        XCTAssertEqual(cursor.samples.map(\.id), [nil, "peer"])
        XCTAssertEqual(cursor.samples.map(\.entry), [main[1], peer[1]])
        XCTAssertEqual(cursor.samples[0].metrics.trendArrow, VelocityMetrics.metrics(for: main, at: 1).trendArrow)
        XCTAssertEqual(cursor.samples[1].metrics.trendArrow, VelocityMetrics.metrics(for: peer, at: 1).trendArrow)
    }

    func testCursorOmitsDistantAndOffscreenPeerValues() throws {
        let main = entry(300, 110)
        let domain = time(290)...time(600)
        let peer = trace([entry(280, 100), entry(500, 140)])
        let cursor = try XCTUnwrap(ChartCursor(date: main.timestamp, primary: [main], peers: [peer], domain: domain))
        XCTAssertEqual(cursor.samples.map(\.entry), [main])
        XCTAssertNil(ChartCursor(date: main.timestamp, primary: [], peers: [], domain: domain))
    }

    private func time(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: Double(seconds)) }
    private func entry(_ seconds: Int64, _ value: Double) -> GlucoseEntry {
        GlucoseEntry(date: seconds * 1000, sgv: value)
    }
    private func trace(_ entries: [GlucoseEntry]) -> MirrorTrace {
        MirrorTrace(sensor: MirrorSensor(index: 1, name: "peer", displayName: "Peer",
                                         startTime: nil, endTime: nil, finished: false,
                                         family: "Test", viewMode: 0, isCurrent: false), entries: entries)
    }
}

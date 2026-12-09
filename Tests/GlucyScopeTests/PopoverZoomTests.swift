import XCTest
import Observation
@testable import GlucyScope

final class PopoverZoomTests: XCTestCase {
    func testLiveKeepsZoomAndFollowsNewReadings() throws {
        let zoom = PopoverZoomState()
        let end = Date(timeIntervalSince1970: 100_000)
        let range = end.addingTimeInterval(-3600)...end
        zoom.snapshot(auto: range, fullFirst: end.addingTimeInterval(-86_400), fullLast: end, futureBound: end)
        zoom.zoom(by: 2, around: nil)
        zoom.panX(bySeconds: -500)
        XCTAssertFalse(zoom.isFollowingLive)
        let manual = try XCTUnwrap(zoom.xRange)
        XCTAssertLessThan(manual.upperBound, end)
        zoom.returnToLive()
        XCTAssertTrue(zoom.isFollowingLive)
        let live = try XCTUnwrap(zoom.xRange)
        XCTAssertEqual(live.upperBound, end)
        XCTAssertEqual(live.upperBound.timeIntervalSince(live.lowerBound), manual.upperBound.timeIntervalSince(manual.lowerBound))

        let next = end.addingTimeInterval(60)
        let updated = try XCTUnwrap(zoom.range(following: next.addingTimeInterval(-3600)...next))
        XCTAssertEqual(updated.upperBound, next)
        XCTAssertEqual(updated.lowerBound.timeIntervalSince(live.lowerBound), 60)
        zoom.zoom(by: 2, around: nil)
        XCTAssertFalse(zoom.isFollowingLive)
        zoom.reset()
        XCTAssertTrue(zoom.isFollowingLive)
        XCTAssertNil(zoom.xRange)
    }
}

extension PopoverZoomTests {
    func testUpdatingGestureGeometryDoesNotInvalidateChart() {
        let zoom = PopoverZoomState()
        let end = Date(timeIntervalSince1970: 100_000)
        let first = end.addingTimeInterval(-86_400)
        zoom.snapshot(auto: first...end, fullFirst: first, fullLast: end, futureBound: end)
        zoom.zoom(by: 2, around: nil)
        zoom.returnToLive()

        let redraw = expectation(description: "gesture-only state must not invalidate the chart")
        redraw.isInverted = true
        withObservationTracking {
            _ = zoom.xRange
            _ = zoom.range(following: first...end)
            _ = zoom.isFollowingLive
            _ = zoom.yShiftFrac
        } onChange: {
            redraw.fulfill()
        }
        let next = end.addingTimeInterval(60)
        zoom.snapshot(auto: first...next, fullFirst: first, fullLast: next, futureBound: next)
        zoom.plotSize = CGSize(width: 720, height: 330)
        zoom.hoverDate = next
        wait(for: [redraw], timeout: 0.05)
        XCTAssertEqual(zoom.xRange?.upperBound, next)
        XCTAssertGreaterThan(zoom.pxPerSec, 0)
    }
}

import XCTest
@testable import GlucyScope

final class MirrorLaneTests: XCTestCase {
    private func sensor(viewMode: Int) -> MirrorSensor {
        MirrorSensor(index: 0, name: "X-1", displayName: "X-1", startTime: nil, endTime: nil,
                     finished: false, family: "Libre 3", viewMode: viewMode, isCurrent: true)
    }

    private let readings = [
        MirrorReading(time: 1_000, autoMgdl: 100, rawMgdl: 110),
        MirrorReading(time: 1_060, autoMgdl: 102, rawMgdl: nil),
    ]

    func testFollowPhoneUsesViewMode() {
        let autoView = MirrorController.series(readings, sensor: sensor(viewMode: 0), lane: .followPhone, profile: nil)
        XCTAssertEqual(autoView.map(\.sgv), [100, 102])
        let rawView = MirrorController.series(readings, sensor: sensor(viewMode: 3), lane: .followPhone, profile: nil)
        XCTAssertEqual(rawView.map(\.sgv), [110, 102], "raw-primary falls back to auto where raw is missing")
        XCTAssertEqual(rawView.map(\.date), [1_000_000, 1_060_000])
    }

    func testCalibratedLaneAppliesProfile() {
        let profile = CalibrationProfile(json: #"{"sensorId":"X-1","autoEnabled":true,"applyToPast":true,"calibrations":[{"timestamp":500000,"sensorValue":100,"sensorValueRaw":0,"userValue":110,"isEnabled":true,"isRawMode":false}]}"#)!
        XCTAssertFalse(profile.isMmol)
        let calibrated = MirrorController.series(readings, sensor: sensor(viewMode: 0), lane: .autoCalibrated, profile: profile)
        XCTAssertEqual(calibrated.map(\.sgv), [110, 112], "single-point offset +10 mg/dL")
        let plain = MirrorController.series(readings, sensor: sensor(viewMode: 0), lane: .auto, profile: profile)
        XCTAssertEqual(plain.map(\.sgv), [100, 102])
    }
}

import XCTest
@testable import TransitCore

final class JourneyDurationAndLocationTests: XCTestCase {
    func testDoorToDoorHeadlineWaitSubtitleAndArrivalShareOneClock() throws {
        let date=try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-10-15T08:25:00Z"))
        let duration=JourneyDuration(riding:[1620.0],walking:[780.0,120.0],arrivals:[960],at:date)
        XCTAssertEqual(duration.totalSeconds,2700.0)
        XCTAssertEqual(duration.waitingSeconds,180.0)
        XCTAssertTrue(duration.conciseLabel.contains("45"))
        XCTAssertTrue(duration.includedWaitingLabel.contains("3"))
        XCTAssertTrue(duration.arrivalLabel.contains("17:10"))
        let unknown=JourneyDuration(riding:[600],walking:[60,60],arrivals:[nil],at:date)
        XCTAssertEqual(unknown.includedWaitingLabel,unknown.waitingLabel)
        XCTAssertFalse(unknown.arrivalLabel.contains(":"),"Unknown waits must not promise an arrival clock")
    }
    func testTotalIncludesEachWalkRideAndCatchableTransferWithoutPreferencePenalty() {
        let duration = JourneyDuration(riding: [300, 420], walking: [60, 120, 90], arrivals: [180, 720])
        XCTAssertEqual(duration.walkingSeconds, 270)
        XCTAssertEqual(duration.waitingSeconds, 240)
        XCTAssertEqual(duration.ridingSeconds, 720)
        XCTAssertEqual(duration.totalSeconds, 1_230)
        XCTAssertEqual(duration.label, "全程約 21 分")
        let preferenceScore = TripRanking.assess(riding: [300, 420], walking: [60, 120, 90], arrivals: [180, 720]).score
        XCTAssertGreaterThan(preferenceScore, duration.totalSeconds)
    }
    func testEachRideHasAClockThatEndsAtTheArrivalAndNoneWhileAWaitIsUnknown() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-15T08:00:00Z"))
        let walking = [60.0, 120, 90], riding = [300.0, 420]
        let duration = JourneyDuration(riding: riding, walking: walking, arrivals: [180, 720], at: date)
        let times = try XCTUnwrap(duration.rideTimes(walking: walking, riding: riding))
        XCTAssertEqual(times.map(\.board), [180, 720]); XCTAssertEqual(times.map(\.alight), [480, 1_140])
        XCTAssertEqual(try XCTUnwrap(times.last).alight + 90, duration.totalSeconds)
        XCTAssertEqual(duration.clockLabel(after: times[1].board), "16:12")
        let unknown = JourneyDuration(riding: [600], walking: [60, 60], arrivals: [nil], at: date)
        XCTAssertNil(unknown.rideTimes(walking: [60, 60], riding: [600]))
        XCTAssertNil(JourneyDuration(riding: [], walking: [300], arrivals: []).rideTimes(walking: [300], riding: []))
    }
    func testWalkingOnlyAndUnknownWaitRemainHonest() {
        let walk = JourneyDuration(riding: [], walking: [300], arrivals: [])
        XCTAssertEqual(walk.totalSeconds, 300); XCTAssertEqual(walk.waitingSeconds, 0)
        let unknown = JourneyDuration(riding: [300], walking: [30, 60], arrivals: [nil])
        XCTAssertEqual(unknown.uncertainWaits, 1)
        XCTAssertGreaterThan(unknown.totalSeconds, 390)
        let beforeService = JourneyDuration(riding: [300], walking: [30, 60], arrivals: [nil], minimumServiceWaits: [1_800])
        XCTAssertEqual(beforeService.totalSeconds, 2_160)
    }
    func testDeviceDirectionUsesTheShortWayAcrossNorthAndGPSDoesNotExtrapolate() throws {
        var motion = DeviceLocationMotion()
        let start = Coordinate.taipei, target = Coordinate(latitude: start.latitude + 0.0001, longitude: start.longitude)
        motion.update(coordinate: start, heading: 359, elapsed: 0.016, reduceMotion: false)
        motion.update(coordinate: target, heading: 1, elapsed: 0.016, reduceMotion: false)
        let point = try XCTUnwrap(motion.coordinate), heading = try XCTUnwrap(motion.heading)
        XCTAssertGreaterThan(point.latitude, start.latitude); XCTAssertLessThan(point.latitude, target.latitude)
        XCTAssertGreaterThan(heading, 359)
        for _ in 0..<180 { motion.update(coordinate: target, heading: 1, elapsed: 0.016, reduceMotion: false) }
        XCTAssertLessThan(try XCTUnwrap(motion.coordinate).distance(to: target), 0.001)
        XCTAssertEqual(try XCTUnwrap(motion.heading), 1, accuracy: 0.001)
        motion.update(coordinate: nil, heading: nil, elapsed: 0.016, reduceMotion: false)
        XCTAssertNil(motion.coordinate); XCTAssertNil(motion.heading)
    }
    func testLargeGPSCorrectionsAndReducedMotionSnapToReceivedFix() {
        var motion = DeviceLocationMotion()
        let first = Coordinate.taipei, distant = Coordinate(latitude: 25.08, longitude: 121.6)
        motion.update(coordinate: first, heading: 90, elapsed: 0.016, reduceMotion: false)
        motion.update(coordinate: distant, heading: 270, elapsed: 0.016, reduceMotion: false)
        XCTAssertEqual(motion.coordinate, distant)
        motion.update(coordinate: first, heading: 90, elapsed: 0.016, reduceMotion: true)
        XCTAssertEqual(motion.coordinate, first); XCTAssertEqual(motion.heading, 90)
    }
    func testATripSlipsWhenTheBusItCountedOnHasGone() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func timing(_ arrival: Int?) -> JourneyDuration { JourneyDuration(riding: [600], walking: [60, 60], arrivals: [arrival], at: date) }
        XCTAssertFalse(timing(300).hasSlipped(since: timing(300)))
        XCTAssertFalse(timing(480).hasSlipped(since: timing(300)), "Traffic moves every time by a few minutes")
        XCTAssertTrue(timing(900).hasSlipped(since: timing(300)))
        XCTAssertTrue(timing(nil).hasSlipped(since: timing(300)), "An open wait where there was a bus")
        XCTAssertFalse(timing(300).hasSlipped(since: timing(nil)))
    }
}

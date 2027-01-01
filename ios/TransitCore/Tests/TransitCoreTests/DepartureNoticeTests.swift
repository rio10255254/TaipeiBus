import XCTest
@testable import TransitCore

final class DepartureNoticeTests: XCTestCase {
    private let night = ISO8601DateFormatter().date(from: "2027-01-02T03:07:00+08:00")!

    func testTheNoticeComesTenMinutesBeforeTheFirstBusOfTheMorning() {
        let leave = ISO8601DateFormatter().date(from: "2027-01-02T05:00:00+08:00")!
        XCTAssertEqual(DepartureNotice.fires(leave: leave, now: night), leave.addingTimeInterval(-600))
    }
    func testWithLittleTimeLeftItComesAtTheDepartureAndNeverInThePast() {
        for minutes in [4.0, 9, 14] {
            let leave = night.addingTimeInterval(minutes * 60)
            XCTAssertEqual(DepartureNotice.fires(leave: leave, now: night), leave, "\(minutes)")
        }
        for minutes in [-30.0, 0, 2] { XCTAssertNil(DepartureNotice.fires(leave: night.addingTimeInterval(minutes * 60), now: night), "\(minutes)") }
        for minutes in stride(from: 3.0, through: 600, by: 1) {
            let leave = night.addingTimeInterval(minutes * 60), fires = DepartureNotice.fires(leave: leave, now: night)
            XCTAssertNotNil(fires); XCTAssertGreaterThanOrEqual(fires!.timeIntervalSince(night), 180); XCTAssertLessThanOrEqual(fires!, leave)
        }
    }
    func testItLeavesTheMapSoonAfterItsTimeAndIsKeptForALateTap() {
        XCTAssertTrue(DepartureNotice.shows(leave: night, now: night.addingTimeInterval(540)))
        XCTAssertFalse(DepartureNotice.shows(leave: night, now: night.addingTimeInterval(660)))
        XCTAssertFalse(DepartureNotice.isOver(leave: night, now: night.addingTimeInterval(1_800)))
        XCTAssertTrue(DepartureNotice.isOver(leave: night, now: night.addingTimeInterval(3_600)))
    }
    func testTheSameBusAFewMinutesLaterIsTheSameTrip() {
        XCTAssertTrue(DepartureNotice.same(night, night.addingTimeInterval(420)))
        XCTAssertFalse(DepartureNotice.same(night, night.addingTimeInterval(1_200)), "The next bus is another trip")
    }
}

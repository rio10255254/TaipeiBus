import XCTest
@testable import TransitCore

final class ServiceTimingTests: XCTestCase {
    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    func testTheBusAfterAMissedOneDrawsNearByDegrees() throws {
        // The announced bus is gone before the rider is there; they set out a little later each time.
        let service = BusDayService(headway: try XCTUnwrap(BusHeadway(published: "1018")))
        func wait(_ ready: Double) -> BoardingWait { BoardingTime.wait(official: 300, readyAt: ready, buffer: 60, service: service) }
        XCTAssertEqual(wait(360).seconds, 780, accuracy: 15, "With time in hand it is the announced bus and one headway")
        var last = wait(360)
        for ready in stride(from: 370.0, through: 2_400, by: 10) {
            let now = wait(ready)
            XCTAssertLessThan(abs(now.seconds - last.seconds), 25, "Ten seconds later, at \(ready) s")
            XCTAssertLessThanOrEqual(now.lowerSeconds, now.seconds); XCTAssertGreaterThanOrEqual(now.upperSeconds, now.seconds)
            XCTAssertEqual(now.evidence, .headway); XCTAssertTrue(now.missedNext)
            last = now
        }
        XCTAssertGreaterThan(wait(1_070).seconds, 300, "A bus expected within a minute of the rider is not counted on")
    }
    func testPublishedHeadwayEncodingAndHolidayCalendar() throws {
        let headway = try XCTUnwrap(BusHeadway(published: "0710"))
        XCTAssertEqual(headway.lowerSeconds, 420); XCTAssertEqual(headway.upperSeconds, 600)
        XCTAssertEqual(BusHeadway(published: "10-20")?.upperSeconds, 1200)
        for value in ["", "每天", "9999", "0000", "0800~2130"] { XCTAssertNil(BusHeadway(published: value)) }
        XCTAssertTrue(TransitServiceCalendar.isHoliday(date("2026-10-09T04:00:00Z")), "Official National Day observed holiday")
        XCTAssertFalse(TransitServiceCalendar.isHoliday(date("2026-10-08T04:00:00Z")))
        let plan = BusServicePlan(weekday: .init(headway: BusHeadway(published: "0710")),
            holiday: .init(headway: BusHeadway(published: "1020")))
        XCTAssertEqual(plan.service(at: date("2026-10-04T04:00:00Z")).headway?.lowerSeconds, 600)
    }
    func testArrivalMustFollowWalkingAndBoardingBuffer() {
        let missed = BoardingTime.wait(official: 120, readyAt: 140, buffer: 60)
        XCTAssertTrue(missed.missedNext); XCTAssertEqual(missed.evidence, .unknown)
        let atStation = BoardingTime.wait(official: 20, readyAt: 0, buffer: 0)
        XCTAssertEqual(atStation.seconds, 20); XCTAssertEqual(atStation.evidence, .official)
        let reachable = BoardingTime.wait(official: 300, readyAt: 120, buffer: 60)
        XCTAssertEqual(reachable.seconds, 180)
    }
    func testMissedNextUsesRouteHeadwayWithoutPretendingItIsOfficial() throws {
        let service = BusDayService(headway: try XCTUnwrap(BusHeadway(published: "1020")))
        let result = BoardingTime.wait(official: 120, readyAt: 420, buffer: 60, service: service)
        XCTAssertTrue(result.missedNext); XCTAssertEqual(result.evidence, .headway)
        XCTAssertEqual(result.seconds, 600, accuracy: 15)
        XCTAssertEqual(result.lowerSeconds, 300, accuracy: 15); XCTAssertEqual(result.upperSeconds, 900, accuracy: 15)
        XCTAssertTrue(result.label.contains("約"))
    }
    func testNoBusIsGuessedAfterTheLastOneHasGoneBy() throws {
        // 內湖幹線: the last one leaves at 23:30 and passes this stop about ten minutes later.
        let service = BusDayService(window: BusServiceWindow(first: "0450", last: "2330"), headway: BusHeadway(published: "0510"))
        func wait(_ hour: Double, _ minute: Double) -> Double {
            BoardingTime.wait(official: nil, readyAt: 0, buffer: 60, service: service, secondsOfDay: hour * 3_600 + minute * 60, boardingOffset: 600).seconds
        }
        XCTAssertLessThan(wait(22, 0), 600); XCTAssertLessThan(wait(23, 45), 600, "It may be running late")
        // The first of the morning at 04:50, and three quarters of the ten minutes to this stop.
        XCTAssertEqual(wait(1, 14), 3 * 3_600 + 36 * 60 + 450, accuracy: 1); XCTAssertEqual(wait(0, 10), 4 * 3_600 + 40 * 60 + 450, accuracy: 1)
        // A night bus runs across midnight.
        let night = BusDayService(window: BusServiceWindow(first: "2300", last: "0020"), headway: BusHeadway(published: "2030"))
        XCTAssertNil(night.closedFor(secondsOfDay: 23.5 * 3_600, offset: 600)); XCTAssertNil(night.closedFor(secondsOfDay: 0.5 * 3_600, offset: 600))
        XCTAssertNotNil(night.closedFor(secondsOfDay: 2 * 3_600, offset: 600))
        // A bus the city still announces counts, whatever the hour.
        XCTAssertEqual(BoardingTime.wait(official: 300, readyAt: 0, buffer: 60, service: service, secondsOfDay: 4_440, boardingOffset: 600).seconds, 300)
    }
    func testTheFirstBusTakesTimeToComeAlongTheRoute() {
        let service = BusDayService(window: BusServiceWindow(first: "0500", last: "2230"))
        let result = BoardingTime.wait(official: nil, readyAt: 0, buffer: 60, service: service, secondsOfDay: 4 * 3_600, boardingOffset: 1_200, minimumServiceWait: 3_600)
        XCTAssertTrue(result.untilOpening); XCTAssertEqual(result.evidence, .timetable); XCTAssertEqual(result.seconds, 3_600 + 900)
    }
    func testARouteThatRestsIsToldFromARemarkAboutAStop() {
        for note in ["例假日停駛", "例假日及寒暑假停駛", "行經高速公路，一律以兩段票計費;例假日停駛", "例假日停駛；為維本路線行車間距平穩性，調整返程行車間距"] {
            XCTAssertTrue(BusDayService.rests([note], holiday: true), note); XCTAssertFalse(BusDayService.rests([note], holiday: false), note)
        }
        XCTAssertTrue(BusDayService.rests(["", "平常日停駛"], holiday: false)); XCTAssertFalse(BusDayService.rests(["平常日停駛"], holiday: true))
        XCTAssertFalse(BusDayService.rests(["繞駛芳蘭路例假日停駛", "週一及國定假日停駛", ""], holiday: true))
        var resting = BusDayService(); resting.rests = true
        XCTAssertTrue(TripRanking.assess(riding: [600], walking: [60, 60], arrivals: [nil], services: [resting]).unavailable)
        XCTAssertFalse(TripRanking.assess(riding: [600], walking: [60, 60], arrivals: [300], services: [resting]).unavailable, "It is running after all")
    }
    func testAfterTheLastDepartureOfATimetableComesTheFirstOfTomorrow() {
        let result = BoardingTime.wait(official: nil, readyAt: 0, buffer: 60, service: BusDayService(departures: [390, 450, 510]), secondsOfDay: 23 * 3_600, boardingOffset: 120)
        XCTAssertEqual(result.evidence, .timetable); XCTAssertEqual(result.seconds, 7.5 * 3_600 + 120)
    }
    func testTimetableAndServiceNotesAreDistinguished() {
        XCTAssertEqual(BusDayService.publishedDepartures("06:30、07:30、08:30 發車"), [390, 450, 510])
        XCTAssertTrue(BusDayService.publishedDepartures("每日08:00~20:00繞駛醫院，06:30、07:30不停靠").isEmpty)
        let service = BusDayService(departures: [390, 450, 510])
        let result = BoardingTime.wait(official: nil, readyAt: 300, buffer: 60, service: service,
            secondsOfDay: 7 * 3600, boardingOffset: 120)
        XCTAssertEqual(result.evidence, .timetable); XCTAssertEqual(result.seconds, 1620)
    }
    func testMovingWaitingAndArrivalClockAgreeAcrossMidnight() {
        let timing = JourneyDuration(riding: [600], walking: [60, 60], arrivals: [300], at: date("2026-10-04T15:55:00Z"))
        XCTAssertEqual(timing.travelSeconds, 720); XCTAssertEqual(timing.waitingSeconds, 240)
        XCTAssertEqual(timing.totalSeconds, 960); XCTAssertTrue(timing.arrivalLabel.contains("10/5 00:11"))
        let unknown = JourneyDuration(riding: [600], walking: [60, 60], arrivals: [nil], at: date("2026-10-04T04:00:00Z"))
        XCTAssertEqual(unknown.arrivalLabel, "抵達待確認")
        XCTAssertTrue(unknown.label.hasPrefix("行程")); XCTAssertEqual(unknown.waitingLabel, "候車待確認")
    }
    func testReachableTransferClockDoesNotKeepEarlierWaitingUncertainty() throws {
        let service = BusDayService(headway: try XCTUnwrap(BusHeadway(published: "1020")))
        let timing = JourneyDuration(riding: [300, 300], walking: [60, 60, 0], arrivals: [nil, 2100],
            services: [service, nil], at: date("2026-10-04T04:00:00Z"))
        XCTAssertEqual(timing.waitingSeconds, timing.waits.map(\.seconds).reduce(0, +), accuracy: 0.01)
        XCTAssertEqual(timing.totalSeconds, 2400, accuracy: 0.01)
        XCTAssertEqual(timing.lowerTotalSeconds, 2400, accuracy: 0.01)
        XCTAssertEqual(timing.upperTotalSeconds, 2400, accuracy: 0.01)
        XCTAssertEqual(timing.waitingLabel, "候車約 28 分")
        XCTAssertEqual(timing.arrivalLabel, "約 12:40 抵達")
    }
    func testRideVariabilityWidensOnlyTheArrivalClock() throws {
        let at = date("2026-10-04T04:00:00Z")
        let exact = JourneyDuration(riding: [1200], walking: [60, 60], arrivals: [300], at: at)
        XCTAssertEqual(exact.arrivalLabel, "約 12:26 抵達")
        let varied = JourneyDuration(riding: [1200], walking: [60, 60], arrivals: [300], ridingSpreads: [180], at: at)
        XCTAssertEqual(varied.totalSeconds, exact.totalSeconds)
        XCTAssertEqual(varied.waitingLabel, exact.waitingLabel)
        XCTAssertEqual(varied.earliestTotalSeconds, exact.totalSeconds - 180, accuracy: 0.01)
        XCTAssertEqual(varied.latestTotalSeconds, exact.totalSeconds + 180, accuracy: 0.01)
        XCTAssertEqual(varied.arrivalLabel, "約 12:23–12:29 抵達")
        // Catching a fixed official departure absorbs how the first ride ran.
        let transfer = JourneyDuration(riding: [600, 600], walking: [60, 60, 0], arrivals: [300, 2400],
            ridingSpreads: [300, 60], at: at)
        XCTAssertEqual(transfer.latestTotalSeconds - transfer.earliestTotalSeconds, 120, accuracy: 0.01)
    }
    func testTwoUncertainConnectionsHaveConsistentWaitsAndArrivalBounds() throws {
        let service = BusDayService(headway: try XCTUnwrap(BusHeadway(published: "1020")))
        let timing = JourneyDuration(riding: [300, 300], walking: [60, 60, 60], arrivals: [nil, nil],
            services: [service, service], at: date("2026-10-04T04:00:00Z"))
        XCTAssertEqual(timing.waitingSeconds, timing.waits.map(\.seconds).reduce(0, +), accuracy: 0.01)
        XCTAssertEqual(timing.totalSeconds, timing.travelSeconds + timing.waitingSeconds, accuracy: 0.01)
        XCTAssertLessThanOrEqual(timing.lowerTotalSeconds, timing.totalSeconds)
        XCTAssertGreaterThanOrEqual(timing.upperTotalSeconds, timing.totalSeconds)
        XCTAssertTrue(timing.arrivalLabel.contains("–"))
    }
    /// 「明天 12:00 出發、約 43 分鐘、約 12:42 抵達」 did not add up.
    func testTheArrivalIsTheMinuteTheRiderWorksOut() {
        let planned = JourneyDuration(riding: [1_218], walking: [180, 120], arrivals: [1_200], at: date("2026-10-04T04:00:00Z"))
        XCTAssertEqual(planned.totalSeconds, 2_538)
        XCTAssertEqual(planned.conciseLabel, "約 43 分鐘"); XCTAssertEqual(planned.expectedArrivalLabel, "約 12:43 抵達")
        XCTAssertEqual(planned.arrivalClock, "12:43")
        for second in stride(from: 0, to: 60, by: 7) {
            let now = JourneyDuration(riding: [1_218], walking: [180, 120], arrivals: [1_200], at: date("2026-10-04T04:10:00Z").addingTimeInterval(Double(second)))
            XCTAssertEqual(now.arrivalClock, "12:53", "The phone's clock reads 12:10 all that minute")
        }
        let whole = JourneyDuration(riding: [1_200], walking: [180, 120], arrivals: [1_200], at: date("2026-10-04T04:00:00Z"))
        XCTAssertEqual(whole.conciseLabel, "約 42 分鐘"); XCTAssertEqual(whole.arrivalClock, "12:42")
    }
}

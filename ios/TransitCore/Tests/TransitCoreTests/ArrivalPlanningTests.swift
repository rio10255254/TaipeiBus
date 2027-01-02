import XCTest
@testable import TransitCore

final class ArrivalPlanningTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-10-22T04:00:00Z")!
    private let deadline = ISO8601DateFormatter().date(from: "2026-10-23T01:00:00Z")!
    private func trip(published: Bool = true, timetable: Bool = false) -> TransitTrip {
        let a = Coordinate(latitude: 25.04, longitude: 121.52), b = Coordinate(latitude: 25.06, longitude: 121.52)
        var route = BusRoute(id: "test", parentID: "test", name: "test", variantName: "", departure: "A", destination: "B")
        if published {
            let service = BusDayService(window: BusServiceWindow(first: "0600", last: "2200"),
                headway: timetable ? nil : BusHeadway(lowerSeconds: 600, upperSeconds: 900),
                departures: timetable ? [480, 510, 540] : [])
            route.servicePlans = ["0": BusServicePlan(weekday: service, holiday: service)]
        }
        let stops = [BusStop(id: "a", routeID: "test", stationID: "a", name: "A", direction: "0", sequence: 1, coordinate: a),
                     BusStop(id: "b", routeID: "test", stationID: "b", name: "B", direction: "0", sequence: 2, coordinate: b)]
        let ride = TransitRide(route: route, direction: "0", stops: stops, coordinates: [a, b])
        return TransitTrip(rides: [ride], accessDistance: 100, egressDistance: 100, transferDistance: 0, score: 0, rideSeconds: [900])
    }
    func testFuturePlanUsesPublishedHeadwaysWithExplicitMargin() throws {
        let result = try XCTUnwrap(ArrivalPlanning.assess(trip(), metadata: .init(), arriveBy: deadline, walking: [120, 180], now: now))
        XCTAssertEqual(result.assessment.waits.first?.evidence, .headway)
        XCTAssertGreaterThanOrEqual(deadline.timeIntervalSince(result.latestArrival), 600)
        XCTAssertLessThan(deadline.timeIntervalSince(result.latestArrival), 660)
        XCTAssertGreaterThan(result.departure, now)
        XCTAssertLessThanOrEqual(result.earliestArrival, result.latestArrival)
    }
    /// 08:00 and then 08:30, two minutes' walk away: how near the first one is to leaving without the rider.
    func testABusIsWeighedByHowLittleTimeIsLeftToSetOut() throws {
        let trip = trip(timetable: true), eight = deadline.addingTimeInterval(-3_600)
        func haste(_ before: Double, walk: Double = 120) -> TripRanking.Haste? {
            let date = eight.addingTimeInterval(-before)
            let value = TripRanking.assessment(trip, estimates: .init(), at: date, walkingDurations: [walk, 180])
            return TripRanking.haste(trip, assessed: value, estimates: .init(), at: date, walkingDurations: [walk, 180])
        }
        XCTAssertNil(haste(300), "Two minutes to get going, two to walk and one at the stop")
        XCTAssertEqual(try XCTUnwrap(haste(240)).chance, 0.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(haste(240)).cost, 1_800, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(haste(180)).chance, 1, accuracy: 0.001)
        XCTAssertNil(haste(179), "That one has gone: the trip is on the next, with time enough")
        XCTAssertNil(haste(60, walk: 0), "At the stop already")
    }
    /// Off one bus and on to another that comes every forty minutes.
    func testAChangeThatMayFailSaysWhatItWouldCost() throws {
        let noon = ISO8601DateFormatter().date(from: "2026-10-21T04:00:00Z")!
        let rare = BusDayService(window: BusServiceWindow(first: "0600", last: "2200"), headway: nil, departures: [737, 777, 817])
        let often = BusDayService(window: BusServiceWindow(first: "0600", last: "2200"), headway: BusHeadway(lowerSeconds: 240, upperSeconds: 360), departures: [])
        func trip(_ second: Int, _ service: BusDayService, relief: ((Int, Double) -> Double?)? = nil) -> JourneyDuration {
            JourneyDuration(riding: [360, 1_800], walking: [300, 60, 60], arrivals: [480, second], services: [often, service],
                            boardingOffsets: [0, 0], ridingSpreads: [72, 360], at: noon, boardingBuffers: [60, 90], relief: relief)
        }
        // At the second stop after fifteen minutes, its bus two and a half minutes later.
        let near = trip(1_050, rare), change = try XCTUnwrap(near.change)
        XCTAssertEqual(near.changes.count, 2); XCTAssertNil(near.changes[0])
        XCTAssertEqual(change.cost, 2_370, accuracy: 1); XCTAssertEqual(change.chance, 0.07, accuracy: 0.01); XCTAssertTrue(change.presses)
        XCTAssertEqual(near.totalSeconds, 2_910, accuracy: 0.1, "No time that is shown changes")
        XCTAssertEqual(near.ahead?.map(\.board), [480, 1_050]); XCTAssertEqual(near.ahead?.map(\.alight), [840, 2_850])
        XCTAssertEqual(near.changeNote(1), "轉車很趕，沒趕上要多等約 40 分。"); XCTAssertNil(near.changeNote(0))
        XCTAssertNil(trip(1_260, rare).change, "Six minutes to change are enough")
        XCTAssertNotEqual(trip(1_050, often).change?.presses, true, "The next one comes at once")
        let other = trip(1_050, rare) { index, leaves in
            XCTAssertEqual(index, 1); XCTAssertEqual(leaves, 1_050, accuracy: 0.1)
            return 300
        }
        XCTAssertEqual(other.change?.cost, 300); XCTAssertNotEqual(other.change?.presses, true, "Another bus goes there too")
        XCTAssertNil(other.changeNote(1))
        XCTAssertEqual(trip(960, rare).changeNote(1), "前一班可能趕不上，已算搭下一班。")
    }
    func testMissingServiceDataCannotInventFutureDeparture() {
        XCTAssertNil(ArrivalPlanning.assess(trip(published: false), metadata: .init(), arriveBy: deadline, walking: [120, 180], now: now))
    }
    func testHeadwaysDoNotInventServiceAfterTheLastBus() throws {
        let late = ISO8601DateFormatter().date(from: "2026-10-23T15:30:00Z")!
        let result = try XCTUnwrap(ArrivalPlanning.assess(trip(), metadata: .init(), arriveBy: late, walking: [120, 180], now: now))
        let boarding = result.departure.addingTimeInterval(120 + result.assessment.waits[0].upperSeconds)
        XCTAssertLessThanOrEqual(BusServiceWindow.secondsOfDay(at: boarding), 22 * 3600)
    }
    func testScheduledDepartureDoesNotRequireFixedPointConvergence() throws {
        let result = try XCTUnwrap(ArrivalPlanning.assess(trip(timetable: true), metadata: .init(), arriveBy: deadline,
            walking: [120, 180], now: now))
        XCTAssertEqual(result.assessment.waits.first?.evidence, .timetable)
        XCTAssertLessThanOrEqual(result.latestArrival.addingTimeInterval(600), deadline)
    }
    func testInvalidWalksPastAndDistantDeadlinesAreRejected() {
        for walks in [[120.0], [Double.nan, 0], [-1, 20]] {
            XCTAssertNil(ArrivalPlanning.assess(trip(), metadata: .init(), arriveBy: deadline, walking: walks, now: now))
        }
        for date in [now, now.addingTimeInterval(-1), now.addingTimeInterval(91 * 86_400)] {
            XCTAssertNil(ArrivalPlanning.assess(trip(), metadata: .init(), arriveBy: date, walking: [120, 180], now: now))
        }
    }
    func testPreferenceDoesNotAlterDisplayedArrival() throws {
        let a = try XCTUnwrap(ArrivalPlanning.assess(trip(), metadata: .init(), arriveBy: deadline, walking: [120, 180], now: now))
        var preference = LiveSettings.Planning(); preference.walkingWeight = 2.8
        let b = try XCTUnwrap(ArrivalPlanning.assess(trip(), metadata: .init(), arriveBy: deadline, walking: [120, 180], preferences: preference, now: now))
        XCTAssertEqual(a.departure, b.departure)
        XCTAssertEqual(a.latestArrival, b.latestArrival)
        XCTAssertGreaterThan(b.assessment.score, a.assessment.score)
    }
}

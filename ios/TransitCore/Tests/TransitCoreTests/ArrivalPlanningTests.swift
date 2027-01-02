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

import XCTest
@testable import TransitCore

/// Departures of Taipei's and New Taipei's buses, as build-bus-schedules.py packs them.
final class BusSchedulesTests: XCTestCase {
    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + ":00+08:00")! }
    private func schedules(_ variants: String, silent: String = "") throws -> BusSchedules {
        try BusSchedules(data: Data(#"{"schema":1,"updated":"2026-12-25","source":"","license":"","silent":[\#(silent)],"variants":{\#(variants)}}"#.utf8))
    }
    /// Routes along one road, a stop every 500 m; the way back calls at the same places.
    private func metadata(_ routes: [(id: String, parent: String, places: ClosedRange<Int>, back: Bool)]) -> TransitMetadata {
        var result = TransitMetadata()
        for route in routes {
            result.routes[route.id] = BusRoute(id: route.id, parentID: route.parent, name: route.parent, variantName: route.id, departure: "起點", destination: "終點")
            for direction in route.back ? ["0", "1"] : ["0"] {
                let places = direction == "0" ? Array(route.places) : route.places.reversed()
                for (index, place) in places.enumerated() {
                    let point = Coordinate(latitude: 25.04, longitude: 121.4 + Double(place) * 0.005)
                    let stop = BusStop(id: "\(route.id):\(direction):\(index)", routeID: route.parent, stationID: "s\(place)", name: "站\(place)",
                                       direction: direction, sequence: index, coordinate: point)
                    result.stops[stop.id] = stop
                    result.paths[route.id, default: []].append(StopReference(stopID: stop.id, sequence: (direction == "0" ? 0 : 1_000) + index))
                    result.stations[stop.stationID] = Station(id: stop.stationID, name: stop.name, coordinate: point, address: "", bearing: "E", stopIDs: [])
                }
            }
        }
        result.rebuildRouteCatalog()
        return result
    }

    func testEachDayHasItsOwnDeparturesAndAHolidayRunsAsASunday() throws {
        var city = metadata([("1", "1", 0...10, false)])
        // 62: Monday to Friday; 64: Saturday; nothing on Sunday.
        city.apply(try schedules(#""1":[0,[[62,"360 20 40",[]],[64,"600",[]]]]"#))
        let plan = try XCTUnwrap(city.routes["1"]?.servicePlans["0"])
        XCTAssertEqual(plan.service(at: date("2026-12-28T08:00")).departures, [360, 380, 420])
        XCTAssertEqual(plan.service(at: date("2026-12-26T08:00")).departures, [600])
        XCTAssertTrue(plan.service(at: date("2026-12-27T08:00")).rests)
        XCTAssertTrue(plan.service(at: date("2026-12-25T08:00")).rests, "A Friday, but a public holiday")
        XCTAssertNil(city.routes["1"]?.servicePlans["1"], "It does not come back")
    }

    func testTheHeadwayIsTheOneOfTheHour() throws {
        var city = metadata([("1", "1", 0...10, false)])
        city.apply(try schedules(#""1":[0,[[127,"",[[360,540,5,10],[540,960,20,30],[1080,1470,10,14]]]]]"#))
        let plan = try XCTUnwrap(city.routes["1"]?.servicePlans["0"])
        XCTAssertEqual(plan.service(at: date("2026-12-28T08:00")).headway?.upperSeconds, 600)
        XCTAssertEqual(plan.service(at: date("2026-12-28T12:00")).headway?.upperSeconds, 1_800)
        XCTAssertEqual(plan.service(at: date("2026-12-28T17:00")).window?.firstMinute, 1_080, "A break in the afternoon: it opens again at six")
        XCTAssertEqual(plan.service(at: date("2026-12-29T00:10")).headway?.upperSeconds, 840, "Yesterday's last buses still run")
    }

    func testABusThatGoesOutAndBackReturnsAfterTheWayOut() throws {
        var city = metadata([("1", "1", 0...20, true)])
        city.apply(try schedules(#""1":[0,[[127,"360 60",[]]]]"#))
        let route = try XCTUnwrap(city.routes["1"]), back = try XCTUnwrap(route.servicePlans["1"]).service(at: date("2026-12-28T05:00"))
        XCTAssertGreaterThan(back.approachSeconds, 1_200); XCTAssertLessThan(back.approachSeconds, 3_600)
        XCTAssertEqual(back.departures.map { Double($0) }, [360, 420].map { $0 + (back.approachSeconds / 60).rounded() })
        let known = BoardingTime.wait(official: nil, readyAt: 0, buffer: 0, service: back, secondsOfDay: 5 * 3_600)
        XCTAssertEqual(known.evidence, .timetable)
        XCTAssertGreaterThan(known.upperSeconds - known.seconds, back.approachSeconds * 0.25, "The time it left the terminal says less about it here")
    }

    func testAPartOfARouteIsLeftToTheWholeAndASeasonalOneToTheLiveFeed() throws {
        var city = metadata([("1", "1", 0...20, false), ("half", "1", 0...10, false), ("flowers", "2", 0...20, false)])
        city.apply(try schedules(#""1":[0,[[127,"360 60",[]]]]"#, silent: #""half","flowers""#))
        XCTAssertEqual(city.routes["half"]?.isPartial, true); XCTAssertEqual(city.routes["1"]?.isPartial, false)
        XCTAssertEqual(city.routes["flowers"]?.isPartial, false)
        XCTAssertEqual(city.routes["flowers"]?.servicePlans["0"]?.service(at: date("2026-12-28T12:00")).rests, true)
        let trips = MultimodalPlanner(metadata: city).plan(from: Coordinate(latitude: 25.04, longitude: 121.4), to: Coordinate(latitude: 25.04, longitude: 121.45), at: date("2026-12-28T05:50"))
        XCTAssertFalse(trips.isEmpty); XCTAssertEqual(Set(trips.flatMap { $0.rides.map(\.route.id) }), ["1"])
    }

    func testAfterTheOneThatIsMissedComesTheNextInTheTimetable() {
        let service = BusDayService(departures: [480, 510, 540])
        // At 08:00 the 08:00 bus is 4 minutes late here and the rider needs 10.
        let wait = BoardingTime.wait(official: 240, readyAt: 600, buffer: 60, service: service, secondsOfDay: 28_800)
        XCTAssertTrue(wait.missedNext); XCTAssertEqual(wait.seconds, 1_200)
        // The one missed at 08:26 is the 08:30 bus running early: that one does not come again.
        let late = BoardingTime.wait(official: 1_560, readyAt: 1_700, buffer: 60, service: service, secondsOfDay: 28_800)
        XCTAssertEqual(late.seconds, 3_600 - 1_700)
    }

    func testThreeBusesInARowAreFound() throws {
        var city = metadata([("1", "1", 0...20, false), ("2", "2", 20...40, false), ("3", "3", 40...60, false)])
        city.apply(try schedules(["1", "2", "3"].map { #""\#($0)":[0,[[127,"",[[300,1380,10,10]]]]]"# }.joined(separator: ",")))
        let trips = MultimodalPlanner(metadata: city).plan(from: Coordinate(latitude: 25.04, longitude: 121.4), to: Coordinate(latitude: 25.04, longitude: 121.7), at: date("2026-12-28T08:00"))
        XCTAssertEqual(trips.first?.rides.map(\.route.id), ["1", "2", "3"])
    }

    func testADamagedFileIsRefused() {
        XCTAssertThrowsError(try BusSchedules(data: Data(#"{"schema":2,"updated":"","silent":[],"variants":{}}"#.utf8)))
        XCTAssertThrowsError(try BusSchedules(data: Data("[]".utf8)))
    }
}

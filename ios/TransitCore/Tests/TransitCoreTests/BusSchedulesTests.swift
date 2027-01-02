import XCTest
@testable import TransitCore

/// Departures of Taipei's and New Taipei's buses, as the cities publish them.
final class BusSchedulesTests: XCTestCase {
    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + ":00+08:00")! }
    /// Sunday is 1. A band is 「0600-0900/5-10」.
    private func rows(_ id: String, days: [Int] = Array(1...7), _ times: [String] = [], bands: [String] = []) -> BusSchedules {
        var result = BusSchedules(departures: days.flatMap { day in times.map { ["PathAttributeId": Int(id) as Any, "DateType": "0", "DateValue": String(day), "DepartureTime": $0] } })
        result.add(BusSchedules(headways: days.flatMap { day in bands.map { band in
            let parts = band.split(whereSeparator: { "-/".contains($0) }).map(String.init)
            return ["PathAttributeId": Int(id) as Any, "DateType": "0", "DateValue": String(day), "StartTime": parts[0], "EndTime": parts[1], "LongHeadway": parts[2], "LowHeadway": parts[3]]
        } }))
        return result
    }
    private func apply(_ parts: BusSchedules..., to city: inout TransitMetadata) {
        for part in parts { city.schedules.add(part) }
        city.applySchedules()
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
        apply(rows("1", days: [2, 3, 4, 5, 6], ["0600", "0620", "0700"]), rows("1", days: [7], ["1000"]), to: &city)
        let plan = try XCTUnwrap(city.routes["1"]?.servicePlans["0"])
        XCTAssertEqual(plan.service(at: date("2026-12-28T08:00")).departures, [360, 380, 420])
        XCTAssertEqual(plan.service(at: date("2026-12-26T08:00")).departures, [600])
        XCTAssertTrue(plan.service(at: date("2026-12-27T08:00")).rests)
        XCTAssertTrue(plan.service(at: date("2026-12-25T08:00")).rests, "A Friday, but a public holiday")
        XCTAssertNil(city.routes["1"]?.servicePlans["1"], "It does not come back")
    }

    func testTheHeadwayIsTheOneOfTheHour() throws {
        var city = metadata([("1", "1", 0...10, false)])
        apply(rows("1", bands: ["0600-0900/5-10", "0900-1600/20-30", "1800-0030/10-14"]), to: &city)
        let plan = try XCTUnwrap(city.routes["1"]?.servicePlans["0"])
        XCTAssertEqual(plan.service(at: date("2026-12-28T08:00")).headway?.upperSeconds, 600)
        XCTAssertEqual(plan.service(at: date("2026-12-28T12:00")).headway?.upperSeconds, 1_800)
        XCTAssertEqual(plan.service(at: date("2026-12-28T17:00")).window?.firstMinute, 1_080, "A break in the afternoon: it opens again at six")
        XCTAssertEqual(plan.service(at: date("2026-12-29T00:10")).headway?.upperSeconds, 840, "Yesterday's last buses still run")
    }

    func testABusThatGoesOutAndBackReturnsAfterTheWayOut() throws {
        var city = metadata([("1", "1", 0...20, true)])
        apply(rows("1", ["0600", "0700"]), to: &city)
        let route = try XCTUnwrap(city.routes["1"]), back = try XCTUnwrap(route.servicePlans["1"]).service(at: date("2026-12-28T05:00"))
        XCTAssertGreaterThan(back.approachSeconds, 1_200); XCTAssertLessThan(back.approachSeconds, 3_600)
        XCTAssertEqual(back.departures.map { Double($0) }, [360, 420].map { $0 + (back.approachSeconds / 60).rounded() })
        let known = BoardingTime.wait(official: nil, readyAt: 0, buffer: 0, service: back, secondsOfDay: 5 * 3_600)
        XCTAssertEqual(known.evidence, .timetable)
        XCTAssertGreaterThan(known.upperSeconds - known.seconds, back.approachSeconds * 0.25, "The time it left the terminal says less about it here")
    }

    func testAPartOfARouteIsLeftToTheWholeAndASeasonalOneToTheLiveFeed() throws {
        var city = metadata([("1", "1", 0...20, false), ("11", "1", 0...10, false), ("12", "2", 0...20, false)])
        // 11 is half of 1, as its vehicles report it; 12 runs in the flower season.
        apply(rows("1", ["0600", "0700"]), to: &city)
        XCTAssertEqual(city.routes["11"]?.isPartial, true); XCTAssertEqual(city.routes["1"]?.isPartial, false)
        XCTAssertEqual(city.routes["12"]?.isPartial, false)
        XCTAssertEqual(city.routes["12"]?.servicePlans["0"]?.service(at: date("2026-12-28T12:00")).rests, true)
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
        apply(rows("1", bands: ["0500-2300/10-10"]), rows("2", bands: ["0500-2300/10-10"]), rows("3", bands: ["0500-2300/10-10"]), to: &city)
        let trips = MultimodalPlanner(metadata: city).plan(from: Coordinate(latitude: 25.04, longitude: 121.4), to: Coordinate(latitude: 25.04, longitude: 121.7), at: date("2026-12-28T08:00"))
        XCTAssertEqual(trips.first?.rides.map(\.route.id), ["1", "2", "3"])
    }

    func testDeparturesBesideHeadwaysAreReadAsHeadways() throws {
        var city = metadata([("1", "1", 0...10, false)])
        apply(rows("1", ["0600", "0620", "0640", "2200", "2230"], bands: ["0700-2100/10-15"]), to: &city)
        let plan = try XCTUnwrap(city.routes["1"]?.servicePlans["0"])
        XCTAssertTrue(plan.service(at: date("2026-12-28T12:00")).departures.isEmpty, "Five departures are not the whole day")
        XCTAssertEqual(plan.service(at: date("2026-12-28T06:10")).headway?.upperSeconds, 1_200)
        XCTAssertEqual(plan.service(at: date("2026-12-28T12:00")).headway?.upperSeconds, 900)
        XCTAssertEqual(plan.service(at: date("2026-12-28T22:10")).headway?.upperSeconds, 1_800)
    }

    func testTheCitysFilesAreReadWithTheOthers() throws {
        func feed(_ rows: String) -> Data { Data(#"{"EssentialInfo":{"UpdateTime":"2026/12/25 21:43:31"},"BusInfo":[\#(rows)]}"#.utf8) }
        func planned(_ time: String, _ day: String, _ status: String) -> String {
            #"{"stopTimes":{"stopTime":[{"stopSequence":1,"departureTime":"\#(time)"}]},"specialDays":{"specialDay":[{"dates":{"date":["\#(day)"]},"serviceStatus":"\#(status)"}]}}"#
        }
        var city = try FeedDecoder.metadata(sources: [(source: "tpe", feeds: [
            "GetRoute": feed(#"{"Id":10001,"pathAttributeId":100011,"nameZh":"1","pathAttributeName":"1","departureZh":"甲","destinationZh":"乙"}"#),
            "GetStop": feed(#"{"Id":1,"routeId":10001,"nameZh":"甲","goBack":"0","seqNo":1,"latitude":"25.04","longitude":"121.5","stopLocationId":1},{"Id":2,"routeId":10001,"nameZh":"乙","goBack":"0","seqNo":2,"latitude":"25.04","longitude":"121.52","stopLocationId":2}"#),
            "GetPathDetail": feed(#"{"pathAttributeId":100011,"stopId":1,"sequenceNo":1},{"pathAttributeId":100011,"stopId":2,"sequenceNo":2}"#),
            "GetTimeTable": feed(#"{"Id":1,"PathAttributeId":100011,"DateType":"0","DateValue":"2","DepartureTime":"0810","IsLastBus":"0"},{"Id":2,"PathAttributeId":100011,"DateType":"1","DateValue":"20250101","DepartureTime":"0900","IsLastBus":"0"}"#),
            "GetSpecTimeTable": Data(#"{"specificTimeTables":{"specificTimeTable":[{"subRouteID":"100011","direction":"null","timeTables":{"timeTable":[\#(planned("06:00", "2026-12-31", "1")),\#(planned("23:50", "2026-12-31", "1")),\#(planned("09:00", "2026-12-31", "2")),\#(planned("07:30", "2027-01-05", "1"))]}}]}}"#.utf8),
            "GetSemiTimeTable": Data("broken".utf8)])])
        city.applySchedules()
        let plan = try XCTUnwrap(city.routes["100011"]?.servicePlans["0"])
        XCTAssertEqual(plan.service(at: date("2026-12-28T08:00")).departures, [490])
        XCTAssertTrue(plan.service(at: date("2026-12-29T08:00")).rests)
        // The dates with a plan of their own, and only those; its last bus is still under way after midnight.
        XCTAssertEqual(plan.service(at: date("2026-12-31T08:00")).departures, [360, 1_430])
        XCTAssertEqual(plan.service(at: date("2027-01-05T07:00")).departures, [450])
        XCTAssertTrue(plan.service(at: date("2027-01-01T00:20")).departures.contains(1_430))
        XCTAssertTrue(plan.service(at: date("2027-01-01T08:00")).rests)
    }
}

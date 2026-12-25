import XCTest
@testable import TransitCore

/// Buses known only by their published timetable (Taichung), as build-city-bus.py writes them.
final class TimetabledCityTests: XCTestCase {
    private func feed(_ rows: String) -> Data { Data(#"{"EssentialInfo":{"UpdateTime":"2026-12-25T00:00:00+08:00"},"BusInfo":[\#(rows)]}"#.utf8) }
    /// 300 along a straight road: a stop every 500 m, out by the timetable and back by the headway of the way out.
    private func city() throws -> TransitMetadata {
        let route = #"""
        {"Id":"TXG300","pathAttributeId":"TXG300","nameZh":"300","pathAttributeName":"300","departureZh":"靜宜大學","destinationZh":"臺中車站",
         "goDepartures":[360,380,400,1320],"goFirstBusTime":"0600","goLastBusTime":"2200","holidayGoRests":true,
         "backFirstBusTime":"0630","backLastBusTime":"2230","backHeadway":"20-40","holidayBackRests":true}
        """#
        var stops: [String] = [], paths: [String] = []
        for direction in 0...1 { for index in 1...9 {
            let id = "TXG300:\(direction):\(index)", place = direction == 0 ? index : 10 - index
            stops.append(#"{"Id":"\#(id)","routeId":"TXG300","nameZh":"第\#(place)站","goBack":"\#(direction)","seqNo":\#(index),"latitude":24.16,"longitude":\#(120.64 + Double(place) * 0.0049),"stopLocationId":"TXG-\#(place)"}"#)
            paths.append(#"{"pathAttributeId":"TXG300","stopId":"\#(id)","sequenceNo":\#(direction * 9 + index)}"#)
        } }
        return try FeedDecoder.metadata(sources: [(source: "txg", feeds: ["GetRoute": feed(route), "GetStop": feed(stops.joined(separator: ",")),
                                                                          "GetPathDetail": feed(paths.joined(separator: ","))])])
    }
    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + ":00+08:00")! }

    func testTheTimetableIsReadAndOnlyTheFirstStopIsExact() throws {
        let metadata = try city(), stop = { (id: String) in try XCTUnwrap(metadata.stops["TXG300:" + id]) }
        XCTAssertTrue(metadata.isTimetabled(try XCTUnwrap(metadata.routes["TXG300"])))
        let first = try XCTUnwrap(metadata.scheduledArrival(stop("0:1"), at: date("2026-12-24T06:05")))
        XCTAssertEqual(first.kind, .next(exact: true)); XCTAssertEqual(first.seconds, 900)
        let along = try XCTUnwrap(metadata.scheduledArrival(stop("0:5"), at: date("2026-12-24T06:20")))
        XCTAssertEqual(along.kind, .next(exact: false))
        // Two kilometres and four stops after 06:20.
        XCTAssertGreaterThan(try XCTUnwrap(along.seconds), 300); XCTAssertLessThan(try XCTUnwrap(along.seconds), 900)
        XCTAssertTrue(along.label.hasPrefix("約"), along.label)
        // The last one leaves at ten and is still on its way a few minutes later; then the day is over.
        XCTAssertNotNil(metadata.scheduledArrival(try stop("0:9"), at: date("2026-12-24T22:05"))?.seconds)
        XCTAssertEqual(metadata.scheduledArrival(try stop("0:9"), at: date("2026-12-24T23:30"))?.kind, .closed)
        // The way back has no published departures: how often, never a minute.
        let back = try XCTUnwrap(metadata.scheduledArrival(stop("1:4"), at: date("2026-12-24T12:00")))
        XCTAssertNil(back.seconds)
        guard case .every(let headway) = back.kind else { return XCTFail("\(back)") }
        XCTAssertEqual(headway.upperSeconds, 2_400)
        guard case .opens? = metadata.scheduledArrival(try stop("1:4"), at: date("2026-12-24T04:00"))?.kind else { return XCTFail("Before the first bus") }
        // 25 December is a holiday and 26 December 2026 a Saturday.
        XCTAssertEqual(metadata.scheduledArrival(try stop("0:1"), at: date("2026-12-26T06:05"))?.kind, .resting)
    }

    func testAStopListsItsBusesByTheTimetableWithoutLiveTimes() throws {
        let metadata = try city(), station = try XCTUnwrap(metadata.stations["TXG-1"])
        let rows = StationArrival.rows(station: station, metadata: metadata, snapshot: TransitSnapshot(), now: date("2026-12-24T06:05"))
        XCTAssertEqual(rows.count, 2); XCTAssertEqual(rows.first?.stop.direction, "0", "The one with a time comes first")
        XCTAssertEqual(rows.first?.busLabel, "15 分鐘"); XCTAssertNil(rows.first?.estimateSeconds)
    }

    func testATripIsPlannedByTheTimetable() throws {
        let metadata = try city()
        let trips = MultimodalPlanner(metadata: metadata).plan(from: Coordinate(latitude: 24.1602, longitude: 120.6449), to: Coordinate(latitude: 24.1602, longitude: 120.6841),
                                                               at: date("2026-12-24T06:05"))
        let trip = try XCTUnwrap(trips.first), wait = TripRanking.assessment(trip, estimates: .init(), at: date("2026-12-24T06:05")).waits[0]
        XCTAssertEqual(trip.rides.map(\.route.name), ["300"]); XCTAssertEqual(wait.evidence, .timetable)
        XCTAssertTrue(MultimodalPlanner(metadata: metadata).plan(from: Coordinate(latitude: 24.1602, longitude: 120.6449), to: Coordinate(latitude: 24.1602, longitude: 120.6841),
                                                                 at: date("2026-12-26T12:00")).isEmpty, "It rests at the weekend")
    }

    /// A coach that only picks up in its own city and only sets down in the next, with a timetable of its own on Fridays.
    private func coach() throws -> TransitMetadata {
        let route = #"""
        {"Id":"THBX1","pathAttributeId":"THBX1","nameZh":"1571","pathAttributeName":"1571","departureZh":"甲地","destinationZh":"丁地",
         "goDepartures":[600],"goWeek":[[660],[600],[600],[600],[600],[600,630],[]]}
        """#
        var stops: [String] = [], paths: [String] = []
        for (index, stop) in [("甲地", 121.50, #""boarding":"on","seconds":0"#), ("乙地", 121.52, #""boarding":"on","seconds":300"#),
                              ("丑地(預約站)", 121.54, #""boarding":"none","seconds":600"#),
                              ("丙地", 121.70, #""boarding":"off","seconds":1500"#), ("丁地", 121.72, #""boarding":"off","seconds":1800"#)].enumerated() {
            stops.append(#"{"Id":"THBX1:0:\#(index + 1)","routeId":"THBX1","nameZh":"\#(stop.0)","goBack":"0","seqNo":\#(index + 1),"latitude":25.04,"longitude":\#(stop.1),"stopLocationId":"THBX-\#(index)",\#(stop.2)}"#)
            paths.append(#"{"pathAttributeId":"THBX1","stopId":"THBX1:0:\#(index + 1)","sequenceNo":\#(index + 1)}"#)
        }
        return try FeedDecoder.metadata(sources: [(source: "thbx", feeds: ["GetRoute": feed(route), "GetStop": feed(stops.joined(separator: ",")),
                                                                           "GetPathDetail": feed(paths.joined(separator: ","))])])
    }
    func testACoachSetsDownOnlyWhereItMay() throws {
        let metadata = try coach(), planner = MultimodalPlanner(metadata: metadata)
        func place(_ longitude: Double) -> Coordinate { Coordinate(latitude: 25.0405, longitude: longitude) }
        func trips(_ from: Double, _ to: Double) -> [TransitTrip] { planner.plan(from: place(from), to: place(to), at: date("2026-12-28T09:50")) }
        let whole = try XCTUnwrap(trips(121.50, 121.72).first)
        XCTAssertEqual(whole.rides.map(\.route.name), ["1571"])
        XCTAssertEqual(whole.rideSeconds[0], 1_800, accuracy: 60, "The timetable's own time")
        XCTAssertTrue(trips(121.50, 121.52).isEmpty, "It does not carry riders within the city")
        XCTAssertTrue(trips(121.70, 121.72).isEmpty)
        XCTAssertTrue(trips(121.54, 121.72).isEmpty, "Only a rider who has booked is picked up there")
    }
    func testEachDayOfTheWeekHasItsOwnDepartures() throws {
        let metadata = try coach(), plan = try XCTUnwrap(metadata.routes["THBX1"]?.servicePlans["0"])
        XCTAssertEqual(plan.service(at: date("2026-12-28T09:00")).departures, [600])
        XCTAssertEqual(plan.service(at: date("2027-01-08T09:00")).departures, [600, 630], "Friday")
        XCTAssertEqual(plan.service(at: date("2026-12-27T09:00")).departures, [660], "Sunday")
        XCTAssertEqual(plan.service(at: date("2026-12-26T09:00")).rests, true, "Saturday")
    }
    func testACoachIsOfferedBesideAFasterTrain() {
        func choice(_ id: String, _ minutes: Double, expense: Double, fare: Int? = nil, coach: Bool = false) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: minutes * 60, walking: 300, waiting: 300, transfers: 1, rentals: 0, unknownWaits: 0, fare: fare, expense: expense, coach: coach)
        }
        let train = choice("hsr", 80, expense: 4_200, fare: 700)
        XCTAssertEqual(JourneyChoiceRanking.recommended([train, choice("coach", 170, expense: 2_000, coach: true), choice("slower", 175, expense: 2_000, coach: true)]), ["hsr", "coach"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([train, choice("coach", 260, expense: 2_000, coach: true)]), ["hsr"], "Not at three times the time")
        // The other way about: where the coach is best, one train stands beside it unless it takes far longer.
        let quick = choice("coach", 100, expense: 2_000, coach: true)
        XCTAssertEqual(JourneyChoiceRanking.recommended([quick, choice("train", 135, expense: 1_800, fare: 238)]), ["coach", "train"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([quick, choice("slow train", 175, expense: 2_100, fare: 238)]), ["coach"])
        // Late at night the night coach is there first; the morning's train stands beside it.
        let morning = JourneyChoice(id: "morning", group: "morning", elapsed: 590 * 60, walking: 300, waiting: 300, transfers: 1, rentals: 0, unknownWaits: 0,
                                    fare: 1_490, expense: 8_940, idle: 420 * 60)
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("night coach", 336, expense: 4_000, coach: true), morning]), ["night coach", "morning"])
        // Where the best way begins with a taxi, the best one without stands beside it.
        func way(_ id: String, _ minutes: Double, drives: Bool) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: minutes * 60, walking: 600, waiting: 300, transfers: drives ? 0 : 1, rentals: 0, unknownWaits: 0, drives: drives)
        }
        XCTAssertEqual(JourneyChoiceRanking.recommended([way("taxi", 100, drives: true), way("bus", 150, drives: false), way("slow bus", 170, drives: false)]), ["taxi", "bus"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([train, choice("bus", 170, expense: 0)]), ["hsr"])
    }

    func testACityJoinsTheCatalogOnce() throws {
        let home = try FeedDecoder.metadata(sources: [(source: "tpe", feeds: [
            "GetRoute": feed(#"{"Id":"1","pathAttributeId":"1","nameZh":"1"}"#),
            "GetStop": feed(#"{"Id":"5","routeId":"1","nameZh":"臺北車站","goBack":"0","seqNo":1,"latitude":25.047,"longitude":121.517,"stopLocationId":"9"}"#)])])
        let both = home.adding(try city(), id: "txg")
        XCTAssertNotEqual(both.revision, home.revision); XCTAssertEqual(both.cities, ["txg"])
        XCTAssertEqual(both.routes.count, 2); XCTAssertEqual(both.stations.count, 10); XCTAssertNotNil(both.parents["TXG300"])
        XCTAssertEqual(both.routeCatalog.groups.count, 2)
        XCTAssertEqual(both.adding(try city(), id: "txg").revision, both.revision)
        XCTAssertEqual(RegionCatalog.shared.timetables(around: [Coordinate(latitude: 24.15, longitude: 120.65)]).first?.id, "txg")
        XCTAssertTrue(RegionCatalog.shared.timetables(around: [.taipei]).isEmpty)
    }
}

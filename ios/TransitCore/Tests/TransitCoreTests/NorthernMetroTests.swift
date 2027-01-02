import XCTest
@testable import TransitCore

/// The airport line, the Danhai and Ankeng light rails and the Maokong gondola in the bundled metro network.
final class NorthernMetroTests: XCTestCase {
    private static let metro: MetroNetwork = {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try! MetroNetwork(data: Data(contentsOf: root.appendingPathComponent("TaipeiBus/MetroNetwork.json")))
    }()
    private static let metadata: TransitMetadata = { var value = TransitMetadata(); metro.attach(to: &value); return value }()
    private static let planner = MultimodalPlanner(metadata: metadata)
    private var metro: MetroNetwork { Self.metro }
    private func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + ":00+08:00")! }
    private func station(_ id: String) throws -> MetroStation { try XCTUnwrap(metro.station("metro:" + id), id) }
    private func plans(_ from: String, _ to: String, at date: String) throws -> [TransitTrip] {
        try Self.planner.plan(from: station(from).coordinate, to: station(to).coordinate, maximumWalk: 600, limit: 8, at: at(date))
    }
    private func lines(_ trip: TransitTrip) -> [String] { trip.rides.map { $0.route.parentID.replacingOccurrences(of: "metro:", with: "") } }

    func testTheAirportIsReachedByTheTrainThatArrivesFirst() throws {
        // At 10:00 the next express, 10:12, still arrives before the ordinary train that leaves first.
        let ten = try XCTUnwrap(plans("TYMC:A1", "TYMC:A12", at: "2026-12-28T10:00").first)
        XCTAssertEqual(lines(ten), ["TYMC:AE"]); XCTAssertEqual(ten.rides[0].stopCount, 3); XCTAssertEqual(ten.rides[0].route.name, "機場捷運直達車")
        let wait = try XCTUnwrap(TripRanking.assessment(ten, estimates: .init(), at: at("2026-12-28T10:00")).waits.first)
        XCTAssertEqual(wait.evidence, .timetable); XCTAssertLessThan(wait.seconds, 900)
        // The operator says 35 and 48 minutes or so.
        XCTAssertEqual(ten.rideSeconds[0] / 60, 36, accuracy: 2)
        XCTAssertEqual(try XCTUnwrap(metro.ridingSeconds(routeID: "metro:TYMC:A-1", direction: "0", from: "metro:TYMC:A1", to: "metro:TYMC:A12")) / 60, 48, accuracy: 2)
        // An express does not call at 林口.
        XCTAssertEqual(lines(try XCTUnwrap(plans("TYMC:A1", "TYMC:A7", at: "2026-12-28T10:00").first)), ["TYMC:A"])
        for trip in try plans("TYMC:A1", "TYMC:A9", at: "2026-12-28T10:00") { XCTAssertNotEqual(lines(trip), ["TYMC:AE"]) }
    }

    func testAPlatformWaitsForTheTrainsThatGoTheRidersWay() throws {
        // To 高鐵桃園 an express runs once an hour from 13:00; at any other hour the ones to the airport are of no use.
        let noon = at("2026-12-28T13:05")
        let far = try XCTUnwrap(metro.combinedService(routeID: "metro:TYMC:A-4", direction: "0", from: "metro:TYMC:A1", to: "metro:TYMC:A18", at: noon))
        XCTAssertEqual(far.departures.first { $0 >= 785 }, 840)
        let near = try XCTUnwrap(metro.combinedService(routeID: "metro:TYMC:A-2-SP2", direction: "0", from: "metro:TYMC:A1", to: "metro:TYMC:A12", at: noon))
        XCTAssertLessThanOrEqual(try XCTUnwrap(near.departures.first { $0 >= 785 }), 800)
        // 淡江大學 has the trains of both branches, 崁頂 only its own.
        let trunk = try XCTUnwrap(metro.combinedService(routeID: "metro:NTDLRT:V-1", direction: "0", from: "metro:NTDLRT:V01", to: "metro:NTDLRT:V04", at: noon)).departures.filter { $0 < 1_440 }
        let branch = try XCTUnwrap(metro.combinedService(routeID: "metro:NTDLRT:V-1", direction: "0", from: "metro:NTDLRT:V01", to: "metro:NTDLRT:V11", at: noon)).departures.filter { $0 < 1_440 }
        XCTAssertTrue(Set(branch).isSubset(of: trunk)); XCTAssertGreaterThan(trunk.count, branch.count * 3 / 2)
    }

    func testTheNewLinesMeetTheOldOnes() throws {
        XCTAssertEqual(lines(try XCTUnwrap(plans("TRTC:R28", "NTDLRT:V04", at: "2026-12-28T10:00").first)), ["TRTC:R", "NTDLRT:V"])
        XCTAssertEqual(lines(try XCTUnwrap(plans("NTALRT:K06", "TRTC:G04", at: "2026-12-28T10:00").first)), ["NTALRT:K", "NTMC:Y"])
        XCTAssertEqual(lines(try XCTUnwrap(plans("NTMC:Y18", "TYMC:A12", at: "2026-12-28T10:00").first)), ["NTMC:Y", "TYMC:AE"])
        let main = try XCTUnwrap(metro.transfers.first { $0.from == "metro:TRTC:BL12" && $0.to == "metro:TYMC:A1" })
        XCTAssertTrue((420...720).contains(main.seconds), "The airport line's platforms are a long walk from the others")
    }

    func testTheGondolaRestsOnMondays() throws {
        let tuesday = try plans("TRTCMG:MK01", "TRTCMG:MK04", at: "2026-12-29T11:00")
        let ride = try XCTUnwrap(tuesday.first { lines($0) == ["TRTCMG:MK"] })
        XCTAssertEqual(ride.rides[0].route.mode, .gondola); XCTAssertEqual(ride.rideSeconds[0], 29 * 60, accuracy: 120)
        let monday = try plans("TRTCMG:MK01", "TRTCMG:MK04", at: "2026-12-28T11:00")
        XCTAssertFalse(monday.contains { lines($0).contains("TRTCMG:MK") }, "It is closed for upkeep")
    }

    func testRidersFindThemByName() {
        for (words, line) in [("機捷", "metro:TYMC:A"), ("機場捷運", "metro:TYMC:A"), ("淡海輕軌", "metro:NTDLRT:V"), ("安坑輕軌", "metro:NTALRT:K"), ("貓空纜車", "metro:TRTCMG:MK"), ("貓纜", "metro:TRTCMG:MK")] {
            XCTAssertTrue(Self.metadata.routeCatalog.search(words).prefix(2).contains { $0.route.parentID == line }, words)
        }
        for (words, id) in [("機場第一航廈", "metro:TYMC:A12"), ("高鐵桃園", "metro:TYMC:A18"), ("淡水漁人碼頭", "metro:NTDLRT:V26"), ("耕莘安康院區", "metro:NTALRT:K04")] {
            XCTAssertEqual(Self.metadata.stationSearch.search(words, near: .init(latitude: 25.04, longitude: 121.5)).first?.id, id, words)
        }
    }

    func testFaresAndTheMonthlyPass() {
        let fares = FareTable.shared
        XCTAssertEqual(fares.metroFare(from: "metro:TYMC:A1", to: "metro:TYMC:A12"), 160)
        XCTAssertEqual(fares.metroFare(from: "metro:NTDLRT:V01", to: "metro:NTDLRT:V26"), 30)
        XCTAssertEqual(fares.metroFare(from: "metro:TRTCMG:MK01", to: "metro:TRTCMG:MK04"), 180)
        XCTAssertTrue(FareTable.passOperators.isSuperset(of: ["TYMC", "NTDLRT", "NTALRT"])); XCTAssertFalse(FareTable.passOperators.contains("TRTCMG"))
    }

    func testAStationListsTheTrainsThatRunNow() throws {
        func rows(_ id: String, _ time: String) throws -> [String] {
            StationArrival.rows(station: try XCTUnwrap(Self.metadata.stations["metro:" + id]), metadata: Self.metadata, snapshot: TransitSnapshot(), now: at(time)).filter { $0.stop.direction == "0" }.map { $0.stop.serviceID.replacingOccurrences(of: "metro:TYMC:", with: "") }.sorted()
        }
        XCTAssertEqual(try rows("TYMC:A1", "2026-12-28T10:00"), ["A-1", "A-2-SP2"])
        XCTAssertEqual(try rows("TYMC:A1", "2026-12-28T15:00"), ["A-1", "A-2-SP2", "A-4"])
        XCTAssertEqual(try rows("TYMC:A1", "2026-12-28T23:20"), ["A-2-SP2", "A-2-SP3"], "The last two trains go no further than the airport hotel, and the expresses are done")
        XCTAssertEqual(lines(try XCTUnwrap(plans("TYMC:A1", "TYMC:A12", at: "2026-12-28T23:20").first)), ["TYMC:A"])
        XCTAssertFalse(try rows("TYMC:A1", "2026-12-28T03:00").isEmpty, "By night they are listed as closed")
    }
    func testOneTrackIsDrawnOnce() {
        let drawn = metro.drawnPatterns.filter { ["TYMC", "NTDLRT", "NTALRT", "TRTCMG"].contains($0.pattern.id.split(separator: ":")[1]) }
        XCTAssertEqual(drawn.map(\.pattern.id).sorted(), ["metro:NTALRT:K-1", "metro:NTDLRT:V-1", "metro:NTDLRT:V-2", "metro:TRTCMG:MK-1", "metro:TYMC:A-1"])
        XCTAssertEqual(metro.sharingTrack(["metro:TYMC:AE"]), ["metro:TYMC:A", "metro:TYMC:AE"]); XCTAssertEqual(metro.sharingTrack(["metro:TRTC:R"]), ["metro:TRTC:R"])
        XCTAssertEqual(metro.drawnPatterns.filter { $0.pattern.lineID == "metro:KLRT:C" }.count, 2, "Both halves of the circle")
    }

    func testEveryDepartureMovesAsATrain() {
        for (day, name) in [("2026-12-28T12:00", "Monday"), ("2026-12-27T12:00", "Sunday")] {
            let trains = MetroSchedule.trains(network: metro, day: at(day), operators: ["TYMC", "NTDLRT", "NTALRT", "TRTCMG"])
            XCTAssertEqual(Set(trains.map(\.id)).count, trains.count, "\(name): each train has a name of its own")
            XCTAssertFalse(trains.contains { $0.lineID.contains("TRTCMG") })
            for (line, stops, least) in [("metro:TYMC:A", 22, 120), ("metro:TYMC:AE", 5, 100), ("metro:NTDLRT:V", 11, 80), ("metro:NTALRT:K", 9, 120)] {
                let own = trains.filter { $0.lineID == line }, whole = own.filter { $0.stops.count >= stops }
                XCTAssertGreaterThan(whole.count, least, "\(name) \(line)")
                XCTAssertGreaterThan(Double(whole.count), Double(own.count) * 0.8, "\(name) \(line): \(own.count) trains, \(whole.count) all the way")
                for train in own {
                    for (a, b) in zip(train.stops, train.stops.dropFirst()) {
                        XCTAssertLessThan(a.departure, b.arrival); XCTAssertLessThanOrEqual(b.arrival, b.departure)
                    }
                }
            }
        }
    }
    func testAnExpressPassesTheOrdinaryTrainWhereItWaits() throws {
        let trains = MetroSchedule.trains(network: metro, day: at("2026-12-28T12:00"), operators: ["TYMC"]).filter { $0.direction == "0" }
        // The ordinary train stands at 長庚醫院 for some minutes while the express calls there.
        let ordinary = try XCTUnwrap(trains.first { $0.lineID == "metro:TYMC:A" && $0.stops.count == 22 && $0.stops[0].departure > 36_000 })
        let stop = try XCTUnwrap(ordinary.stops.first { $0.stationID == "metro:TYMC:A8" })
        XCTAssertGreaterThan(stop.departure - stop.arrival, 150)
    }
    func testTheLastTrainToTheAirportLeavesAfterTheLastToTheEndOfTheLine() throws {
        // 23:08 to 環北, then 23:23 and 23:38 as far as the airport.
        let base = try XCTUnwrap(metro.patterns.first { $0.id == "metro:TYMC:A-1" && $0.direction == "0" })
        func runs(_ to: String, _ time: String) -> Bool { metro.isOperating(routeID: base.id, direction: "0", from: "metro:TYMC:A1", to: "metro:TYMC:" + to, at: at("2026-12-28T" + time)) }
        XCTAssertTrue(runs("A12", "23:00")); XCTAssertTrue(runs("A22", "23:00"))
        XCTAssertTrue(runs("A12", "23:30")); XCTAssertFalse(runs("A22", "23:30")); XCTAssertFalse(runs("A12", "23:45"))
    }
}

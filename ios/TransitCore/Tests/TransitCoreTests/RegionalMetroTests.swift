import XCTest
@testable import TransitCore

/// Kaohsiung and Taichung in the bundled metro network.
final class RegionalMetroTests: XCTestCase {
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
    private func plan(_ from: String, _ to: String, at date: String) throws -> TransitTrip {
        try XCTUnwrap(Self.planner.plan(from: station(from).coordinate, to: station(to).coordinate, maximumWalk: 300, limit: 8, at: at(date)).first, "\(from) → \(to)")
    }

    func testSameCodesInTwoCitiesStayTheirOwnLines() throws {
        XCTAssertEqual(metro.line(of: try station("TRTC:R10"))?.id, "metro:TRTC:R")
        XCTAssertEqual(metro.line(of: try station("KRTC:R10"))?.id, "metro:KRTC:R")
        XCTAssertEqual(metro.line(of: try station("TMRT:G9"))?.id, "metro:TMRT:G")
        XCTAssertEqual(Self.metadata.stations["metro:KRTC:R10"]?.address, "R10 · 紅線")
        XCTAssertEqual(Self.metadata.routeCatalog.search("高捷紅線").first?.route.parentID, "metro:KRTC:R")
        XCTAssertEqual(Self.metadata.routeCatalog.search("中捷綠線").first?.route.parentID, "metro:TMRT:G")
    }

    func testKaohsiungDeparturesAreTheStationsOwnTimetable() throws {
        // A Monday: the first train of the day from 小港 is 05:55, then the published ones.
        let monday = at("2026-12-28T05:30")
        let first = try XCTUnwrap(metro.departures(stationID: "metro:KRTC:R3", direction: "0", at: monday).first { $0 >= 330 })
        XCTAssertEqual(first, 355)
        // Just after midnight the evening's last trains are still to come, and then none until morning.
        let night = at("2026-12-29T00:10")
        XCTAssertTrue(metro.isOperating(routeID: "metro:KRTC:R", direction: "0", stationID: "metro:KRTC:R10", at: night))
        XCTAssertEqual(metro.departures(stationID: "metro:KRTC:R10", direction: "0", at: night).first { $0 >= 10 }, 21)
        XCTAssertFalse(metro.isOperating(routeID: "metro:KRTC:R", direction: "0", stationID: "metro:KRTC:R10", at: at("2026-12-29T00:40")))
        let trip = try plan("KRTC:R16", "KRTC:R8", at: "2026-12-28T10:00")
        XCTAssertEqual(trip.rides.map(\.route.lineCode), ["R"])
        let wait = try XCTUnwrap(TripRanking.assessment(trip, estimates: .init(), at: at("2026-12-28T10:00")).waits.first)
        XCTAssertEqual(wait.evidence, .timetable, "A published departure, not half a headway")
        XCTAssertLessThan(wait.seconds, 900)
    }

    func testRedAndOrangeLinesMeetAtFormosaBoulevard() throws {
        let trip = try plan("KRTC:R14", "KRTC:O12", at: "2026-12-28T10:00")
        XCTAssertEqual(trip.rides.map(\.route.lineCode), ["R", "O"])
        XCTAssertEqual(trip.rides[0].alighting.name, "美麗島")
        XCTAssertLessThan(trip.rideSeconds.reduce(0, +), 40 * 60)
    }

    func testCircleLineCrossesItsStartAndTakesTheShorterWay() throws {
        // 輕軌機廠 (C37) → 凱旋中華 (C4) passes the circle's first station.
        let trip = try plan("KLRT:C37", "KLRT:C4", at: "2026-12-28T10:00"), ride = try XCTUnwrap(trip.rides.first)
        XCTAssertEqual(trip.rides.count, 1); XCTAssertEqual(ride.stopCount, 4)
        XCTAssertEqual(ride.route.destination(direction: ride.direction), "順行")
        XCTAssertLessThan(trip.rideSeconds[0], 12 * 60)
        // Every pair rides at most about half the circle, one way or the other.
        let stops = metro.stations.filter { $0.operatorID == "KLRT" }.map(\.id)
        for a in stops {
            for b in stops where a != b {
                let shortest = metro.patterns.filter { $0.lineID == "metro:KLRT:C" }
                    .compactMap { metro.ridingSeconds(routeID: $0.id, direction: $0.direction, from: a, to: b) }.min()
                XCTAssertLessThan(try XCTUnwrap(shortest), 48 * 60, "\(a) → \(b)")
            }
        }
        // The same trains run both halves: one departure row each way.
        let rows = StationArrival.rows(station: try XCTUnwrap(Self.metadata.stations["metro:KLRT:C20"]), metadata: Self.metadata,
                                       snapshot: TransitSnapshot(), now: Date())
        XCTAssertEqual(Set(rows.map(\.stop.direction)), ["0", "1"]); XCTAssertEqual(rows.count, 2)
    }

    func testTaichungLineReachesTheHighSpeedStation() throws {
        let trip = try plan("TMRT:G9", "TMRT:G17", at: "2026-12-28T10:00")
        XCTAssertEqual(trip.rides.map(\.route.lineCode), ["G"])
        XCTAssertEqual(trip.rides[0].route.lineColor, "#84BD00")
        XCTAssertEqual(trip.rideSeconds[0], 17 * 60, accuracy: 4 * 60)
        XCTAssertEqual(try XCTUnwrap(trip.rides[0].railService?.headway).midpoint, 9 * 60)
    }

    func testMetroAndLightRailWalkBetweenTheirStations() throws {
        let trip = try plan("KRTC:R4", "KLRT:C8", at: "2026-12-28T10:00")
        XCTAssertEqual(trip.rides.map(\.route.lineCode), ["R", "C"])
        XCTAssertEqual(trip.rides[0].alighting.name, "凱旋"); XCTAssertEqual(trip.rides[1].boarding.name, "前鎮之星")
    }
}

import XCTest
@testable import TransitCore

/// The trains drawn from published times, over the bundled networks and Friday 2026-12-25, a holiday.
final class ScheduledTrainTests: XCTestCase {
    private static let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("TaipeiBus")
    private static func file(_ name: String) -> Data { try! Data(contentsOf: app.appendingPathComponent(name)) }
    private static let metro = try! MetroNetwork(data: file("MetroNetwork.json")).withLevels(JSONDecoder().decode(MetroLevels.self, from: file("MetroLevels.json")))
    private static let rail = try! RailNetwork(data: file("RailNetwork.json")).withLevels(JSONDecoder().decode(MetroLevels.self, from: file("RailLevels.json")))
    private static let friday = RailTimetable.midnight("2026-12-25")!
    private static let board = ScheduleBoard(metro: metro, rail: rail, timetables: [RailPlannerTests.timetable], days: [friday])
    private func at(_ hour: Int, _ minute: Int = 0) -> Date { Self.friday.addingTimeInterval(Double(hour * 3600 + minute * 60)) }

    func testEveryRunningTrainHasTrackUnderIt() {
        for hour in [6, 9, 12, 18, 22] {
            let date = at(hour), due = Self.board.trains.filter { $0.runs(at: date.timeIntervalSince($0.midnight)) }
            let running = Self.board.running(at: date, ahead: 0)
            XCTAssertEqual(Set(running.map(\.id)), Set(due.map(\.id)), "\(hour)")
            XCTAssertTrue(running.allSatisfy { $0.pose(at: date) != nil })
        }
        XCTAssertEqual(Set(Self.board.trains.map(\.id)).count, Self.board.trains.count, "Each train has its own id")
    }
    func testTrainsMoveAtRealSpeedsAndNeverJump() {
        var fastest: [String: Double] = [:]
        for hour in [8, 18] {
            for train in Self.board.running(at: at(hour), ahead: 600) {
                var last: VehiclePose?
                for second in stride(from: 0.0, through: 600, by: 5) {
                    guard let pose = train.pose(at: at(hour).addingTimeInterval(second)) else { last = nil; continue }
                    if let last {
                        let speed = last.coordinate.distance(to: pose.coordinate) / 5 * 3.6
                        let group = train.train.kind.map(\.rawValue) ?? train.train.lineID
                        if speed > fastest[group] ?? 0 { fastest[group] = speed }
                    }
                    last = pose
                }
            }
        }
        print("FASTEST", fastest.mapValues { Int($0) })
        for (group, speed) in fastest { XCTAssertLessThan(speed, group == "hsr" ? 320 : group.hasPrefix("metro:KLRT") ? 75 : group.hasPrefix("metro:TYMC") ? 115 : group.hasPrefix("metro") ? 100 : 160, group) }
    }
    func testKaohsiungsDeparturesBecomeWholeTrains() {
        let red = Self.board.trains.filter { $0.lineID == "metro:KRTC:R" && $0.direction == "0" }
        let through = red.filter { $0.stops.count == 25 }
        XCTAssertGreaterThan(Double(through.count), Double(red.count) * 0.95, "Trains run the whole line")
        let circle = Self.board.trains.filter { $0.lineID == "metro:KLRT:C" }
        print("CIRCLE", circle.count, circle.map { $0.stops.count }.sorted())
        XCTAssertLessThan(circle.count, 60, "A circle train goes on round instead of ending at the last station of the list")
        XCTAssertTrue(circle.contains { $0.stops.count > 76 })
        // Every published departure belongs to one train, within a minute or so of its time.
        for line in ["R", "O"] {
            let trains = Self.board.trains.filter { $0.lineID == "metro:KRTC:" + line && $0.direction == "0" }
            for id in Set(trains.flatMap { $0.stops.dropLast().map(\.stationID) }) {
                let table = Self.metro.departures(stationID: id, direction: "0", serviceDay: Self.friday)
                let drawn = trains.compactMap { $0.stops.dropLast().first { $0.stationID == id }?.departure }.sorted()
                XCTAssertEqual(drawn.count, table.count, id)
                for (a, b) in zip(drawn, table) { XCTAssertLessThan(abs(a - Double(b * 60)), 100, id) }
            }
        }
    }
    func testTaichungRunsAtItsPublishedHeadway() {
        let north = Self.board.trains.filter { $0.lineID == "metro:TMRT:G" && $0.direction == "0" }
        XCTAssertTrue(north.allSatisfy { $0.basis == .headway })
        let starts = north.filter { $0.stops.count == 18 }.map { $0.stops[0].departure }.sorted()
        XCTAssertEqual(starts.first, 6 * 3600); XCTAssertEqual(starts.last, 24 * 3600)
        let noon = starts.filter { $0 > 11 * 3600 && $0 < 13 * 3600 }
        XCTAssertTrue(zip(noon, noon.dropFirst()).allSatisfy { $1 - $0 == 480 }, "Every eight minutes on a holiday")
        XCTAssertTrue(north.contains { $0.stops[0].stationID != north.first { $0.stops.count == 18 }!.stops[0].stationID && $0.stops[0].departure == 6 * 3600 }, "The first trains also start along the line")
    }
    func testATrainStandsAtItsPlatformThenLeaves() throws {
        let train = try XCTUnwrap(Self.board.trains.first { $0.kind == .hsr && $0.stops.count > 3 && $0.stops[0].departure > 9 * 3600 })
        let running = try XCTUnwrap(Self.board.running(at: train.midnight.addingTimeInterval(train.stops[1].departure - 5)).first { $0.id == train.id })
        let standing = try XCTUnwrap(running.position(at: train.midnight.addingTimeInterval(train.stops[1].departure - 5)))
        XCTAssertTrue(standing.atPlatform); XCTAssertEqual(standing.previousIndex, 1)
        let station = try XCTUnwrap(Self.rail.station(train.stops[1].stationID))
        XCTAssertLessThan(running.pose(at: train.midnight.addingTimeInterval(train.stops[1].departure - 5))!.coordinate.distance(to: station.coordinate), 250)
        let moving = try XCTUnwrap(running.position(at: train.midnight.addingTimeInterval(train.stops[1].departure + 60)))
        XCTAssertFalse(moving.atPlatform); XCTAssertEqual(moving.nextIndex, 2)
        XCTAssertNil(running.position(at: train.midnight.addingTimeInterval(train.stops.last!.arrival + 600)))
        // The cars follow each other along the track, the front one ahead.
        let now = train.midnight.addingTimeInterval(train.stops[1].departure + 300)
        let front = running.pose(at: now, offset: 100)!, back = running.pose(at: now, offset: -100)!
        XCTAssertEqual(front.coordinate.distance(to: back.coordinate), 200, accuracy: 5)
    }
    func testTrainsKeepToTheMountainAndTheCoast() throws {
        for (via, station) in [(1, RailNetwork.mountain), (2, RailNetwork.coast)] {
            let leg = try XCTUnwrap(Self.rail.leg(from: "rail:TRA:1250", to: "rail:TRA:3360", via: via))
            let place = Self.rail.station(station)!.coordinate
            XCTAssertLessThan(leg.line.coordinates.map { $0.distance(to: place) }.min()!, 400)
        }
        // The high-speed line stands on its viaduct south of 台中.
        let leg = try XCTUnwrap(Self.rail.leg(from: "rail:THSR:1040", to: "rail:THSR:1043"))
        XCTAssertGreaterThan(stride(from: 0, to: leg.length, by: 200).map { leg.sample($0).height }.max()!, 12)
    }
}

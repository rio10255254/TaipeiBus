import XCTest
@testable import TransitCore

final class AirportLineTests: XCTestCase {
    private static let metro = try! MetroNetwork(data: Data(contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("TaipeiBus/MetroNetwork.json")))
    private static let now = ISO8601DateFormatter().date(from: "2026-12-30T12:30:00+08:00")!
    private static let board = ScheduleBoard(metro: metro, rail: .empty, timetables: [], days: [now], operators: ["TYMC"])

    /// The place a train has by its timetable `late` seconds before, as the operator would report it now.
    private func report(_ running: RunningTrain, late: Double, at date: Date) -> AirportTrainReport? {
        guard let place = running.position(at: date.addingTimeInterval(-late)) else { return nil }
        func order(_ index: Int) -> Double { AirportLineFeed.order(running.train.stops[index].stationID)! }
        return AirportTrainReport(car: running.id, express: running.train.lineID.hasSuffix("AE"), direction: running.train.direction,
            from: order(place.previousIndex), to: order(place.atPlatform ? place.previousIndex : place.nextIndex), observedAt: date, crowding: [.roomy, .busy, .roomy, .some])
    }

    func testTheFeedIsReadAndNothingElseIsBelieved() throws {
        let json = """
        {"TRAIN_103":{"Datetime":"2026-12-30T04:29:00Z","CarNo":"103","Direction":"S","Location":{"Type":"Station","Station":"A07","From_Station":"A07","To_Station":"A08"},
          "Crowding_Color":{"Car1":"#04D77E","Car2":"#FEDB1F","Car3":"#F89620","Car4":"#04D77E"}},
         "TRAIN_203":{"Datetime":"2026-12-30T04:29:10Z","CarNo":"203","Direction":"N","Location":{"Type":"Between_Stations","From_Station":"A10","To_Station":"A09a"},"Crowding_Color":{}},
         "TRAIN_104":{"Datetime":"2026-12-30T04:10:00Z","CarNo":"104","Direction":"N","Location":{"Type":"Station","Station":"A07"},"Crowding_Color":{}},
         "TRAIN_105":{"Datetime":"2026-12-30T04:29:10Z","CarNo":"105","Direction":"S","Location":{"Type":"Between_Stations","From_Station":"A10","To_Station":"A09"},"Crowding_Color":{}},
         "Note":"text"}
        """
        let trains = try AirportLineFeed.parse(Data(json.utf8), serverDate: Self.now, receivedAt: Self.now)
        XCTAssertEqual(trains.map(\.car), ["103", "203"], "One is twenty minutes old and one runs backwards")
        XCTAssertEqual(trains[0].crowding, [.roomy, .some, .busy, .roomy]); XCTAssertFalse(trains[0].express)
        XCTAssertEqual([trains[1].from, trains[1].to], [10, 9.5]); XCTAssertTrue(trains[1].express)
        XCTAssertThrowsError(try AirportLineFeed.parse(Data("[]".utf8), serverDate: nil, receivedAt: Self.now))
    }
    func testEveryLateTrainIsKnownAndHowLate() throws {
        var tracker = AirportLineTracker(network: Self.metro)
        for step in 0..<6 {
            let at = Self.now.addingTimeInterval(Double(step) * 60), running = Self.board.running(at: at)
            tracker.ingest(running.compactMap { report($0, late: 180, at: at) }, schedule: running.map(\.train), at: at)
        }
        XCTAssertGreaterThan(tracker.trains.count, 12)
        for known in tracker.trains.values {
            XCTAssertEqual(known.car, known.trainID, "Each is the train it is")
            XCTAssertLessThanOrEqual(known.low, 180); XCTAssertGreaterThanOrEqual(known.high, 180)
        }
        let delays = tracker.trains.values.map(\.delay).sorted()
        XCTAssertGreaterThan(delays[delays.count / 2], 60, "Between two stations a delay shows only as far as it must")
    }
    func testOneOddReportHardlyMovesATrain() throws {
        let running = Self.board.running(at: Self.now), schedule = running.map(\.train)
        let train = try XCTUnwrap(running.first { value in value.position(at: Self.now).map { !$0.atPlatform && $0.previousIndex > 3 } == true && value.train.lineID == "metro:TYMC:A" })
        var tracker = AirportLineTracker(network: Self.metro)
        tracker.ingest([try XCTUnwrap(report(train, late: 0, at: Self.now))], schedule: schedule, at: Self.now)
        let later = Self.now.addingTimeInterval(60)
        tracker.ingest([try XCTUnwrap(report(train, late: 400, at: later))], schedule: schedule, at: later)
        XCTAssertLessThanOrEqual(abs(try XCTUnwrap(tracker.trains[train.id]).delay), AirportLineTracker.step)
    }
    func testALateTrainRunsLateWithoutJumping() throws {
        let running = try XCTUnwrap(Self.board.running(at: Self.now).first { value in value.position(at: Self.now).map { $0.previousIndex > 2 && $0.nextIndex < value.train.stops.count - 3 } == true })
        var late = running
        late.news = LiveTrainNews(lag: TrainLag(from: 0, to: 120, since: Self.now), observedAt: Self.now, crowding: [])
        XCTAssertEqual(late.position(at: Self.now), running.position(at: Self.now), "It starts from where it was drawn")
        let then = Self.now.addingTimeInterval(300)
        XCTAssertEqual(late.position(at: then), running.position(at: then.addingTimeInterval(-120)))
        var last = -1.0
        for second in stride(from: 0.0, through: 300, by: 5) {
            let place = try XCTUnwrap(late.position(at: Self.now.addingTimeInterval(second))), along = Double(place.previousIndex) + place.progress
            XCTAssertGreaterThanOrEqual(along, last - 0.0001, "Never backwards"); last = along
        }
        let stop = late.train.stops[late.train.stops.count - 2].stationID
        XCTAssertEqual(try XCTUnwrap(late.departure(from: stop, at: then)).date.timeIntervalSince(try XCTUnwrap(running.departure(from: stop, at: then)).date), 120, accuracy: 0.01)
    }
    func testTheWaitIsForTheReportedTrainUnlessAnotherComesFirst() throws {
        let board = "metro:TYMC:A7", all = Self.board.running(at: Self.now)
        let service = try XCTUnwrap(Self.metro.combinedService(routeID: "metro:TYMC:A-1", direction: "0", from: board, at: Self.now))
        let first = try XCTUnwrap(all.filter { $0.train.lineID == "metro:TYMC:A" && $0.train.direction == "0" }.compactMap { t in t.departure(from: board, at: Self.now).map { (t, $0.date) } }.min { $0.1 < $1.1 })
        func next(_ news: LiveTrainNews?) -> (train: RunningTrain, date: Date)? {
            AirportLineTracker.next(from: board, to: nil, lineIDs: ["metro:TYMC:A"], direction: "0", departures: service.departures,
                running: all.map { var t = $0; if t.id == first.0.id { t.news = news }; return t }, at: Self.now)
        }
        XCTAssertNil(next(nil), "Nothing is reported")
        let late = LiveTrainNews(lag: TrainLag(from: 150, to: 150, since: Self.now), observedAt: Self.now, crowding: [.roomy])
        let found = try XCTUnwrap(next(late))
        XCTAssertEqual(found.train.id, first.0.id); XCTAssertEqual(found.date.timeIntervalSince(first.1), 150, accuracy: 1)
        XCTAssertNil(next(LiveTrainNews(lag: late.lag, observedAt: Self.now.addingTimeInterval(-600), crowding: [])), "Old news is no news")
    }
}

import XCTest
@testable import TransitCore

/// The bundled railway network with every train of Friday 2026-12-25, a holiday.
final class RailPlannerTests: XCTestCase {
    static let network: RailNetwork = {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try! RailNetwork(data: Data(contentsOf: root.appendingPathComponent("TaipeiBus/RailNetwork.json")))
    }()
    static let timetable = try! RailTimetable(data: Data(contentsOf: Bundle.module.url(forResource: "rail-2026-12-25", withExtension: "json")!))
    static let planner = RailPlanner(network: network, timetables: [timetable])
    private var network: RailNetwork { Self.network }
    private func at(_ time: String) -> Date { ISO8601DateFormatter().date(from: "2026-12-25T\(time):00+08:00")! }
    private func clock(_ date: Date) -> String {
        let c = RailTimetable.calendar.dateComponents([.day, .hour, .minute], from: date)
        return (c.day == 26 ? "+" : "") + String(format: "%02d:%02d", c.hour!, c.minute!)
    }
    private func station(_ name: String, highSpeed: Bool = false) throws -> RailStation {
        try XCTUnwrap(network.stations.first { $0.name == name && $0.isHighSpeed == highSpeed }, name)
    }
    private func access(_ stations: [RailStation], seconds: Double = 0) -> [RailAccess] { stations.map { RailAccess(stationID: $0.id, seconds: seconds) } }
    private func describe(_ j: RailJourney) -> String {
        "\(clock(j.leave)) " + j.legs.map { "\($0.train.kind.name)\($0.train.shownNumber) \(network.station($0.from)!.name)\(clock($0.departure))→\(network.station($0.to)!.name)\(clock($0.arrival))" }
            .joined(separator: " / ") + " \(clock(j.arrive)) $\(j.fare ?? -1)"
    }

    func testNetworkHasEveryStationTrackAndOfficialFare() throws {
        XCTAssertEqual(network.stations.filter(\.isHighSpeed).count, 12); XCTAssertEqual(network.stations.count, 252)
    }
    func testFaresAreTheOfficialOnes() throws {
        let taipei = try station("台北"), kaohsiung = try station("高雄")
        XCTAssertEqual(network.fare(from: taipei.id, to: kaohsiung.id, kind: .emu3000), 994)
        XCTAssertEqual(network.fare(from: kaohsiung.id, to: taipei.id, kind: .chuKuang), 767)
        XCTAssertEqual(network.fare(from: taipei.id, to: kaohsiung.id, kind: .local), 640)
        XCTAssertEqual(network.fare(from: taipei.id, to: try station("花蓮").id, kind: .taroko), 583)
        let north = try station("台北", highSpeed: true), south = try station("左營", highSpeed: true)
        XCTAssertEqual(network.fare(from: north.id, to: south.id, kind: .hsr), 1490)
        XCTAssertEqual(network.fare(from: north.id, to: south.id, kind: .hsr, unreserved: true), 1445)
        XCTAssertNil(network.fare(from: taipei.id, to: taipei.id, kind: .local))
        // Every pair of TRA stations has a price, and a longer class is never cheaper.
        for a in network.stations.filter({ !$0.isHighSpeed }) {
            for b in network.stations.filter({ !$0.isHighSpeed && $0.id != a.id }) {
                let local = try XCTUnwrap(network.fare(from: a.id, to: b.id, kind: .local)), express = try XCTUnwrap(network.fare(from: a.id, to: b.id, kind: .tzeChiang))
                XCTAssertGreaterThan(local, 0); XCTAssertGreaterThanOrEqual(express, local)
            }
        }
    }
    func testAStationBoardListsWhatLeavesNext() throws {
        let zuoying = try station("左營", highSpeed: true), board = Self.timetable.departures(from: zuoying.id, after: at("09:00"))
        XCTAssertGreaterThan(board.count, 30)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(board.first).departure, at("09:00")); XCTAssertLessThan(board[0].departure, at("09:30"))
        XCTAssertEqual(board.map(\.departure), board.map(\.departure).sorted())
        // Trains ending here leave for nowhere.
        XCTAssertTrue(board.allSatisfy { $0.terminusID != zuoying.id })
        XCTAssertTrue(Self.timetable.departures(from: zuoying.id, after: at("23:59")).isEmpty)
    }
    func testTheFareIsWeighedAgainstTheTime() {
        func choice(_ id: String, _ minutes: Double, fare: Int) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: minutes * 60, walking: 600, waiting: 600, transfers: 1, rentals: 0, unknownWaits: 0, fare: fare, expense: Double(fare) * 6)
        }
        let fast = choice("hsr", 150, fare: 1_490), slow = choice("tra", 294, fare: 994)
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for: slow, versus: fast), "省 496 元，慢 2 小時 24 分")
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for: fast, versus: slow), "快 2 小時 24 分，貴 496 元")
        XCTAssertEqual(Set(JourneyChoiceRanking.recommended([fast, slow])), ["hsr", "tra"])
    }
    func testEveryTrainRunsOverRealTrackAtARealSpeed() throws {
        for train in Self.timetable.trains {
            for (a, b) in zip(train.calls, train.calls.dropFirst()) {
                let from = try XCTUnwrap(network.station(a.stationID)), to = try XCTUnwrap(network.station(b.stationID))
                let hours = Double(max(1, b.arrival - a.departure) + 1) / 60, speed = from.coordinate.distance(to: to.coordinate) / 1_000 / hours
                XCTAssertLessThan(speed, train.kind == .hsr ? 300 : 135, "\(train.id) \(from.name) → \(to.name)")
            }
        }
        let path = network.path(through: [try station("台北").id, try station("高雄").id])
        let length = zip(path, path.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
        XCTAssertEqual(length / 1_000, 371, accuracy: 6)
        XCTAssertLessThan(path.first!.distance(to: try station("台北").coordinate), 150)
    }
    func testTrainsAfterMidnightKeepGoing() throws {
        let overnight = Self.timetable.trains.filter { $0.calls.last!.arrival >= 1_440 }
        XCTAssertGreaterThan(overnight.count, 10)
        XCTAssertTrue(Self.timetable.trains.allSatisfy { t in zip(t.calls, t.calls.dropFirst()).allSatisfy { $0.departure <= $1.arrival } })
    }
    func testDirectHighSpeedJourneyMatchesTheTimetable() throws {
        let from = [try station("台北", highSpeed: true)], to = [try station("左營", highSpeed: true)]
        let found = Self.planner.journeys(from: access(from), to: access(to), earliest: at("10:00"))
        XCTAssertTrue(found.contains { describe($0).contains("高鐵121 台北10:31→左營12:05") }, found.prefix(5).map(describe).joined(separator: "\n"))
        for j in found { XCTAssertGreaterThanOrEqual(j.leave, at("10:00")); XCTAssertEqual(j.legs[0].departure.timeIntervalSince(j.leave), from[0].entrySeconds) }
        // Each later start arrives later: nothing here is beaten by another train.
        for (a, b) in zip(found, found.dropFirst()) { XCTAssertLessThanOrEqual(a.arrive, b.arrive) }
    }
    /// The scan against a plain search of every train and every single change, for many pairs and times.
    func testScanFindsTheEarliestArrivalAPlainSearchFinds() throws {
        let names = ["台北", "瑞芳", "新竹", "苗栗", "台中", "彰化", "斗六", "台南", "高雄", "屏東", "台東", "花蓮", "宜蘭", "樹林", "汐止"]
        let trains = Self.timetable.trains
        func plain(_ a: RailStation, _ b: RailStation, _ from: Date) -> Date? {
            let start = Int(from.timeIntervalSince(Self.timetable.midnight) + a.entrySeconds), out = Int(b.exitSeconds)
            var direct = Int.max, reach: [String: [(time: Int, train: String)]] = [:]
            for t in trains {
                guard let i = t.calls.firstIndex(where: { $0.stationID == a.id && $0.departure * 60 >= start }) else { continue }
                for call in t.calls[(i + 1)...] {
                    if call.stationID == b.id { direct = min(direct, call.arrival * 60 + out) }
                    reach[call.stationID, default: []].append((call.arrival * 60, t.id))
                }
            }
            for t in trains {
                guard let end = t.calls.firstIndex(where: { $0.stationID == b.id }), end > 0 else { continue }
                for call in t.calls[..<end] {
                    let own = network.station(call.stationID)!
                    let ways = [(own.id, own.changeSeconds)] + network.walks(from: own.id).map { ($0.to, $0.seconds) }
                    if ways.contains(where: { way in (reach[way.0] ?? []).contains { $0.train != t.id && $0.time + Int(way.1) <= call.departure * 60 } }) {
                        direct = min(direct, t.calls[end].arrival * 60 + out)
                    }
                }
            }
            return direct == .max ? nil : Self.timetable.midnight.addingTimeInterval(Double(direct))
        }
        var checked = 0
        for (i, a) in names.enumerated() {
            for (j, b) in names.enumerated() where (i * 7 + j * 3) % 4 == 0 && a != b {
                let from = try station(a), to = try station(b), start = at(["06:10", "09:35", "15:20"][(i + j) % 3])
                let found = Self.planner.journeys(from: access([from]), to: access([to]), earliest: start, window: 10 * 3_600, maximumChanges: 1).map(\.arrive).min()
                XCTAssertEqual(found, plain(from, to, start), "\(a) → \(b) \(clock(start))"); checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 30)
    }
    func testChangesLeaveTimeAndLegsConnect() throws {
        let pairs = [("瑞芳", "嘉義"), ("花蓮", "台中"), ("內灣", "台南"), ("菁桐", "高雄"), ("車埕", "台北")]
        for (a, b) in pairs {
            let found = Self.planner.journeys(from: access([try station(a)]), to: access([try station(b)]), earliest: at("08:00"), window: 8 * 3_600)
            XCTAssertFalse(found.isEmpty, "\(a) → \(b)")
            for j in found {
                for (x, y) in zip(j.legs, j.legs.dropFirst()) {
                    let need = x.to == y.from ? network.station(x.to)!.changeSeconds : try XCTUnwrap(network.walks(from: x.to).first { $0.to == y.from }?.seconds)
                    XCTAssertGreaterThanOrEqual(y.departure.timeIntervalSince(x.arrival), need, describe(j)); XCTAssertNotEqual(x.train.id, y.train.id)
                }
                XCTAssertNotNil(j.fare)
            }
        }
    }
    func testOffersGiveEachKindOfTrainWithTheFastestFirst() throws {
        let from = access([try station("台北"), try station("台北", highSpeed: true)], seconds: 300)
        let to = access([try station("高雄")], seconds: 300) + access([try station("左營", highSpeed: true)], seconds: 1_500)
        let offers = Self.planner.offers(from: from, to: to, at: at("10:00"))
        XCTAssertEqual(offers.map(\.family), ["hsr", "express"], offers.map { describe($0) }.joined(separator: "\n"))
        XCTAssertLessThan(offers[1].fare!, offers[0].fare!)
        let later = Self.planner.following(offers[0], from: from[1], to: to[1], at: at("10:00"))
        XCTAssertGreaterThanOrEqual(later.count, 3)
        XCTAssertTrue(zip([offers[0]] + later, later).allSatisfy { $0.leave < $1.leave })
    }
    func testArrivingByATimeLeavesAsLateAsPossible() throws {
        let from = access([try station("台北", highSpeed: true)], seconds: 600), to = access([try station("台中", highSpeed: true)], seconds: 600)
        let offer = try XCTUnwrap(Self.planner.offers(from: from, to: to, at: at("08:00"), deadline: at("14:00")).first)
        XCTAssertLessThanOrEqual(offer.arrive, at("14:00"))
        XCTAssertGreaterThan(offer.leave, at("12:00"), describe(offer))
        XCTAssertTrue(Self.planner.following(offer, from: from[0], to: to[0], at: at("08:00"), deadline: at("14:00")).allSatisfy { $0.leave < offer.leave })
    }
    func testShortHopsInTheCapital() throws {
        let offers = Self.planner.offers(from: access([try station("汐止")], seconds: 240), to: access([try station("台北")], seconds: 240), at: at("08:00"))
        XCTAssertEqual(offers.first?.family, "local"); XCTAssertEqual(offers.first?.legs.count, 1)
        XCTAssertLessThan(offers[0].arrive.timeIntervalSince(at("08:00")), 50 * 60, describe(offers[0]))
    }
    func testCandidatesNearAPoint() {
        func names(_ lat: Double, _ lon: Double) -> [String] {
            RailPlanner.candidates(near: Coordinate(latitude: lat, longitude: lon), network: network).map { ($0.station.isHighSpeed ? "高鐵" : "") + $0.station.name }
        }
        let xinyi = names(25.0330, 121.5654); XCTAssertTrue(xinyi.contains("松山") && xinyi.contains("台北") && xinyi.contains("高鐵台北"), "\(xinyi)")
        let taichung = names(24.1620, 120.6400); XCTAssertTrue(taichung.contains("台中") && taichung.contains("高鐵台中"), "\(taichung)")
        let hualien = names(23.9769, 121.6044); XCTAssertTrue(hualien.contains("花蓮")); XCTAssertFalse(hualien.contains { $0.hasPrefix("高鐵") })
        let kenting = names(21.9450, 120.7980); XCTAssertGreaterThanOrEqual(kenting.count, 2)
    }
    func testAWholeDaySearchIsQuick() throws {
        let from = access([try station("台北"), try station("台北", highSpeed: true), try station("松山")], seconds: 600)
        let to = access([try station("高雄"), try station("左營", highSpeed: true)], seconds: 600), began = Date()
        _ = Self.planner.offers(from: from, to: to, at: at("06:00"))
        let seconds = Date().timeIntervalSince(began); print("RAIL_SEARCH seconds", seconds)
        XCTAssertLessThan(seconds, 5)
    }
    func testBrokenTimetablesAreRefused() {
        for text in ["[]", #"{"schema":2}"#, #"{"schema":1,"date":"2026-12-25","stations":["TRA:1000"],"trains":[["TRA","1","local",0,0,[0,300,0,9,5,0]]]}"#,
                     #"{"schema":1,"date":"2026-12-25","stations":["TRA:1000","TRA:1010"],"trains":[["TRA","1","rocket",0,0,[0,300,0,1,5,0]]]}"#] {
            XCTAssertThrowsError(try RailTimetable(data: Data(text.utf8)), text)
        }
    }
}

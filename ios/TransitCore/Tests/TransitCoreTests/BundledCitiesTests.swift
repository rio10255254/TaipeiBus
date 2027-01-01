#if os(macOS) || os(Linux)
import XCTest
@testable import TransitCore

/// The timetables of 桃園 and 基隆 as they ship, beside the metro they lead to.
final class BundledCitiesTests: XCTestCase {
    private static let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("TaipeiBus")
    /// The app's own reader is not part of the package.
    private static func inflated(_ file: URL) throws -> Data {
        let tool = Process(), output = Pipe(); tool.executableURL = URL(fileURLWithPath: "/usr/bin/env"); tool.arguments = ["gzip", "-dc", file.path]
        tool.standardOutput = output; try tool.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); tool.waitUntilExit(); return data
    }
    private static func city(_ id: String) throws -> TransitMetadata {
        var feeds: [String: Data] = [:]
        for name in ["GetRoute", "GetStop", "GetPathDetail", "GetProvider", "GetBusShape", "GetFare"] {
            feeds[name] = try inflated(app.appendingPathComponent("BusMetadata/\(id)/\(name).gz"))
        }
        return try FeedDecoder.metadata(sources: [(source: id, feeds: feeds)])
    }
    private static let circle: Result<TransitMetadata, Error> = Result {
        var value = TransitMetadata(); try MetroNetwork(data: Data(contentsOf: app.appendingPathComponent("MetroNetwork.json"))).attach(to: &value)
        return value.adding(try city("tyn"), id: "tyn").adding(try city("kel"), id: "kel")
    }
    private func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + ":00+08:00")! }

    private static let south: Result<TransitMetadata, Error> = Result {
        var value = TransitMetadata(); try MetroNetwork(data: Data(contentsOf: app.appendingPathComponent("MetroNetwork.json"))).attach(to: &value)
        return value.adding(try city("khh"), id: "khh").adding(try city("txg"), id: "txg")
    }

    private static let towns: Result<TransitMetadata, Error> = Result {
        var value = TransitMetadata(); try MetroNetwork(data: Data(contentsOf: app.appendingPathComponent("MetroNetwork.json"))).attach(to: &value)
        return try ["hsz", "hsq", "ila", "thbh", "thbx"].reduce(value) { $0.adding(try city($1), id: $1) }
    }

    /// Kaohsiung's harbour is crossed by boat: no plan has the rider walk over the water, and the boat is one of its lines.
    func testCijinIsReachedByFerry() throws {
        let planner = MultimodalPlanner(metadata: try Self.south.get()), date = at("2026-12-30T10:00")
        let pier = Coordinate(latitude: 22.6206, longitude: 120.2712), street = Coordinate(latitude: 22.6135, longitude: 120.2680)
        let trips = TripRanking.recommended(planner.plan(from: pier, to: street, at: date), estimates: .init(), at: date)
        let first = try XCTUnwrap(trips.first)
        XCTAssertEqual(first.rides.map(\.route.parentID), ["metro:KCS:F"]); XCTAssertEqual(first.rides[0].route.mode, .ferry)
        XCTAssertLessThan(TripRanking.assessment(first, estimates: .init(), at: date).elapsedSeconds, 35 * 60)
        XCTAssertEqual(FareTable.shared.estimate(first.rides, metadata: TransitMetadata())?.total, 30)
        XCTAssertEqual(FareTable.shared.estimate(first.rides, metadata: TransitMetadata(), fareClass: .elderly)?.total, 15)
        for trip in planner.plan(from: Coordinate(latitude: 22.6394, longitude: 120.3022), to: Coordinate(latitude: 22.6110, longitude: 120.2650), at: date) {
            let last = try XCTUnwrap(trip.rides.last)
            XCTAssertFalse(OpenWater.lies(between: last.alighting.coordinate, and: street), last.route.name + " " + last.alighting.name)
        }
        // At three in the morning no boat runs.
        XCTAssertFalse(planner.plan(from: pier, to: street, at: at("2026-12-30T03:00")).contains { trip in
            trip.rides.contains { $0.route.mode == .ferry } && TripRanking.assessment(trip, estimates: .init(), at: at("2026-12-30T03:00")).elapsedSeconds < 3_600 })
    }

    /// Places drawn at random, always the same ones: whatever the search comes up with has to make sense to someone
    /// standing there. Each rule is one a rider would notice being broken.
    func testRandomTripsMakeSense() throws {
        // The two that were wrong: two stops past the door, and out one stop to meet a bus that comes by anyway.
        try checkRandomTrips(Self.south.get(), in: ["KHH": 14, "TXG": 10], and: [("TXG", "埤頭", "廍子水資源回收中心")])
    }
    /// Where the last bus leaves before nine and the next one may be an hour off.
    func testRandomTripsOfTheTownsMakeSense() throws {
        try checkRandomTrips(Self.towns.get(), in: ["HSZ": 20, "ILA": 20], and: [("ILA", "宜蘭火車站(光復路)", "二結村"), ("HSZ", "香山坑", "光復中學")], at: "2027-01-05T21:40")
    }
    private func checkRandomTrips(_ value: TransitMetadata, in cities: KeyValuePairs<String, Int>, and known: [(String, String, String)], at hour: String = "2027-01-05T14:10") throws {
        struct Draw { var state: UInt64; mutating func next(_ count: Int) -> Int {
            state &+= 0x9E37_79B9_7F4A_7C15; var z = state; z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(count)) } }
        let planner = MultimodalPlanner(metadata: value), times = ["2027-01-05T08:15", "2027-01-05T14:10", "2027-01-09T10:30", "2027-01-05T21:40"].map(at)
        var draw = Draw(state: 11), asked: [(from: BusStop, to: BusStop, at: Date)] = []
        for (city, count) in cities {
            let wanted = asked.count + count
            let stops = value.stops.values.filter { $0.mode == .bus && $0.id.hasPrefix(city) }.sorted { $0.id < $1.id }
            XCTAssertGreaterThan(stops.count, 500)
            while asked.count < wanted {
                let from = stops[draw.next(stops.count)], to = stops[draw.next(stops.count)]
                if (1_500...14_000).contains(from.coordinate.distance(to: to.coordinate)) { asked.append((from, to, times[asked.count % times.count])) }
            }
        }
        for (city, from, to) in known {
            func stop(_ name: String) throws -> BusStop { try XCTUnwrap(value.stops.values.filter { $0.name == name && $0.id.hasPrefix(city) }.min { $0.id < $1.id }, name) }
            asked.append((try stop(from), try stop(to), at(hour)))
        }
        let lock = NSLock(), cases = asked; var odd: [String] = [], answered = 0
        DispatchQueue.concurrentPerform(iterations: cases.count) { index in
            let (from, to, date) = cases[index], origin = from.coordinate, end = to.coordinate
            let judged = planner.plan(from: origin, to: end, at: date).map { ($0, TripRanking.assessment($0, estimates: .init(), at: date)) }.filter { !$0.1.unavailable }
            let trips = Dictionary(judged.map { ($0.0.id, $0.0) }, uniquingKeysWith: { a, _ in a })
            let shown = JourneyChoiceRanking.recommended(judged.map { trip, timing in
                JourneyChoice(id: trip.id, group: trip.familyID, elapsed: timing.elapsedSeconds, walking: timing.walkingSeconds, waiting: 0, transfers: trip.transfers, rentals: 0,
                              unknownWaits: timing.unknownWaits, corridor: trip.corridorID, ending: trip.endingID, lines: trip.linesID)
            }).prefix(4).compactMap { trips[$0] }
            func timing(_ trip: TransitTrip) -> TripAssessment { judged.first { $0.0.id == trip.id }!.1 }
            var found: [String] = []
            for trip in shown {
                let rides = trip.rides, last = rides[rides.count - 1], walked = trip.planningWalkSeconds.reduce(0, +)
                let left = last.alighting.coordinate.distance(to: end)
                if last.stops.dropFirst().dropLast().contains(where: { $0.coordinate.distance(to: end) < left - 250 }) { found.append("rides past the door on \(last.route.name)") }
                for index in rides.indices.dropFirst() {
                    if rides[index - 1].route.parentID == rides[index].route.parentID { found.append("changes from \(rides[index].route.name) to itself") }
                    if rides[index].stops.dropFirst().contains(where: { $0.stationID == rides[index - 1].boarding.stationID }) { found.append("goes out and comes back on \(rides[index].route.name)") }
                }
                if walked >= WholeWalk.seconds(meters: origin.distance(to: end)) { found.append("walks as far as without \(last.route.name)") }
                for (index, ride) in rides.enumerated() where rides.count > 1 && ride.route.mode == .bus && ride.boarding.coordinate.distance(to: ride.alighting.coordinate) < 300 {
                    let before = index == 0 ? origin : rides[index - 1].alighting.coordinate, after = index == rides.count - 1 ? end : rides[index + 1].boarding.coordinate
                    if before.distanceOnFoot(to: after) < 400 { found.append("rides \(ride.route.name) around the corner") }
                }
                if rides.contains(where: { $0.alighting.coordinate.distance(to: end) > origin.distance(to: end) * 3 + 6_000 }) { found.append("goes to another city") }
                if timing(trip).strandedSeconds >= 18_000 { found.append("spends the night at a stop") }
                if timing(trip).heldSeconds > 0, let first = timing(trip).waits.first, first.evidence == .timetable, first.seconds > 1_800 { found.append("sets out later and still waits \(Int(first.seconds / 60)) minutes") }
                if rides.count > 4 { found.append("\(rides.count) rides") }
            }
            for (index, trip) in shown.enumerated() {
                for other in shown[..<index] where trip.linesID != nil && trip.linesID == other.linesID {
                    let a = timing(trip), b = timing(other)
                    if a.elapsedSeconds > b.elapsedSeconds - 300, a.walkingSeconds > b.walkingSeconds - 300, b.unknownWaits <= a.unknownWaits { found.append("lists \(trip.linesID!) twice") }
                }
            }
            lock.lock(); defer { lock.unlock() }
            if !shown.isEmpty { answered += 1 }
            odd += found.map { "\(from.name) → \(to.name): " + $0 }
        }
        XCTAssertEqual(odd, []); XCTAssertGreaterThanOrEqual(answered, cases.count * 9 / 10)
    }

    func testBusFaresOfKaohsiungAndTaichung() throws {
        let value = try Self.south.get()
        func ride(_ route: String, _ direction: String, _ from: Int, _ to: Int) throws -> TransitRide {
            let stops = value.orderedStops(routeID: route, direction: direction)
            return TransitRide(route: try XCTUnwrap(value.routes[route]), direction: direction, stops: Array(stops[(from - 1)...(to - 1)]), coordinates: [])
        }
        func fare(_ ride: TransitRide, _ kind: FareClass = .adult, pass: Bool = false) -> FareTable.Estimate? { FareTable.shared.estimate([ride], metadata: value, fareClass: kind, pass: pass) }
        let short = try ride("KHH100", "0", 4, 10), long = try ride("KHH100", "0", 4, 40)
        XCTAssertEqual(fare(short), .init(total: 15, complete: true)); XCTAssertEqual(fare(short, .student)?.total, 10); XCTAssertEqual(fare(short, .elderly)?.total, 8)
        XCTAssertEqual(fare(long), .init(total: 30, complete: true)); XCTAssertEqual(fare(long, .student)?.total, 20)
        // Between two known prices only the least is said, and the way back has its own.
        XCTAssertEqual(fare(try ride("KHH100", "0", 4, 32)), .init(total: 15, complete: false))
        XCTAssertEqual(fare(try ride("KHH100", "1", 30, 35)), .init(total: 15, complete: true))
        XCTAssertEqual(fare(short, pass: true)?.total, 15, "The northern pass is no use here")
        XCTAssertEqual(fare(try ride("TXG300", "0", 2, 9)), .init(total: 15, complete: false)); XCTAssertEqual(fare(try ride("TXG300", "0", 2, 9), .child)?.total, 11)
        // The metro and a bus in Kaohsiung: no Taipei discount.
        var line = BusRoute(id: "metro:KRTC:O-1", parentID: "metro:KRTC:O", name: "橘線", variantName: "", departure: "", destination: ""); line.mode = .metro
        let metro = TransitRide(route: line, direction: "0", stops: ["O1", "O4"].map { var stop = BusStop(id: $0, routeID: line.id, stationID: "metro:KRTC:" + $0, name: $0, direction: "0", sequence: 1, coordinate: .init(latitude: 22.62, longitude: 120.28)); stop.mode = .metro; return stop }, coordinates: [])
        XCTAssertEqual(FareTable.shared.estimate([metro, short], metadata: value)?.total, 35)
    }

    /// Along 臺灣大道 a dozen routes go the same way: the first to come is the one to take.
    func testAnotherBusFromTheSameStopWillDo() throws {
        let value = try Self.south.get(), stops = value.orderedStops(routeID: "TXG300", direction: "0")
        let from = try XCTUnwrap(stops.first { $0.name.hasPrefix("澄清醫院") }), to = try XCTUnwrap(stops.first { $0.name.hasPrefix("忠明國小") })
        let ride = TransitRide(route: value.routes["TXG300"]!, direction: "0", stops: stops.filter { $0.sequence >= from.sequence && $0.sequence <= to.sequence }, coordinates: [])
        let others = value.companions(of: ride), names = others.map(\.route.name)
        XCTAssertTrue(Set(["302", "304", "307"]).isSubset(of: names), names.joined(separator: " ")); XCTAssertFalse(names.contains("300"))
        XCTAssertEqual(Set(others.map(\.route.parentID)).count, others.count)
        for other in others { XCTAssertEqual(other.boarding.stationID, from.stationID); XCTAssertEqual(other.alighting.name, to.name); XCTAssertFalse(other.coordinates.isEmpty, other.route.name) }
        let date = at("2026-12-30T10:00"), running = CompanionBus.list(others, metadata: value, estimates: .init(), at: date, reach: 240)
        XCTAssertGreaterThan(running.count, 3)
        XCTAssertTrue(running.compactMap(\.seconds).allSatisfy { $0 >= 240 }, "An earlier one is gone before the rider is there")
        XCTAssertEqual(running.compactMap(\.seconds), running.compactMap(\.seconds).sorted())
        XCTAssertLessThan(CompanionBus.list(others, metadata: value, estimates: .init(), at: at("2026-12-30T03:00")).count, 2)
        // For a stop reached at ten past, the first named is the first to come after that.
        let later = CompanionBus.list(others, metadata: value, estimates: .init(), at: date.addingTimeInterval(600), live: false)
        XCTAssertEqual(later.first?.ride.route.name, CompanionBus.list(others, metadata: value, estimates: .init(), at: date, reach: 600).first?.ride.route.name)
        // The trip that takes one of them boards it when the row says it comes, not when it leaves its first stop.
        let clock = at("2026-12-30T10:10"), seconds = BusServiceWindow.secondsOfDay(at: clock)
        for bus in later.prefix(5) {
            let taken = value.timed(bus.ride, at: clock), wait = BoardingTime.wait(official: nil, readyAt: 0, buffer: 0,
                service: taken.route.servicePlans[taken.direction]?.service(at: clock), secondsOfDay: seconds, boardingOffset: taken.boardingOffsetSeconds)
            XCTAssertGreaterThan(taken.fullRouteSeconds, taken.boardingOffsetSeconds)
            if let said = bus.seconds { XCTAssertEqual(wait.seconds, said, accuracy: 1, taken.route.name) }
        }
        // Whichever is taken, the others include the one left.
        XCTAssertTrue(value.companions(of: others[0]).contains { $0.route.parentID == ride.route.parentID })
        func trip(_ ride: TransitRide) -> TransitTrip { TransitTrip(rides: [ride], accessDistance: 0, egressDistance: 0, transferDistance: 0, score: 0, rideSeconds: [600]) }
        XCTAssertEqual(trip(ride).corridorID, trip(others[0]).corridorID)
    }

    func testBothCitiesHaveTheirRoutesStopsAndTimes() throws {
        let value = try Self.circle.get()
        for (source, routes, stations) in [("tyn", 440, 7_000), ("kel", 150, 900)] {
            let own = value.routes.values.filter { $0.source == source }
            XCTAssertGreaterThan(own.count, routes, source); XCTAssertTrue(own.allSatisfy(value.isTimetabled))
            let prefix = try XCTUnwrap(RegionCatalog.shared.sources[source]).idPrefix
            XCTAssertTrue(own.allSatisfy { $0.id.hasPrefix(prefix) })
            XCTAssertGreaterThan(value.stations.keys.filter { $0.hasPrefix(prefix + "-") }.count, stations)
            // A weekday has buses on nearly all of them, and the week of a holiday did not turn weekdays into weekends.
            let running = own.filter { route in ["0", "1"].contains { direction in
                guard let service = route.servicePlans[direction]?.service(at: at("2026-12-28T10:00")) else { return false }
                return !service.rests && (!service.departures.isEmpty || service.headway != nil)
            } }
            XCTAssertGreaterThan(Double(running.count), Double(own.count) * 0.8, source)
        }
        XCTAssertFalse(value.routes.values.contains { $0.source == "kel" && $0.name.hasPrefix("0") }, "Internal numbers are not route names")
    }
    func testTripsWithinTheCitiesAndOnToTaipei() throws {
        let value = try Self.circle.get(), planner = MultimodalPlanner(metadata: value), date = at("2026-12-28T10:00")
        // 大溪老街 to 台北車站: a Taoyuan bus and then a metro.
        let away = planner.plan(from: Coordinate(latitude: 24.8846, longitude: 121.2880), to: Coordinate(latitude: 25.0478, longitude: 121.5170), at: date)
        XCTAssertTrue(away.contains { $0.rides.first?.route.source == "tyn" && $0.rides.last?.route.mode == .metro })
        // 基隆車站 to 八斗子 by the city's own bus, with a time to wait from its timetable.
        let harbour = try XCTUnwrap(planner.plan(from: Coordinate(latitude: 25.1318, longitude: 121.7397), to: Coordinate(latitude: 25.1405, longitude: 121.7950), at: date).first)
        XCTAssertEqual(harbour.rides.map(\.route.source), ["kel"])
        XCTAssertEqual(TripRanking.assessment(harbour, estimates: .init(), at: date).waits.first?.evidence, .timetable)
        XCTAssertTrue((600...2_700).contains(harbour.rideSeconds[0]), "\(harbour.rideSeconds)")
        // The pass of the four cities covers it; without the pass its price is not known.
        XCTAssertEqual(FareTable.shared.estimate(harbour.rides, metadata: value, pass: true)?.total, 0)
        XCTAssertNil(FareTable.shared.estimate(harbour.rides, metadata: value))
    }
    /// Tonight's last bus to a stop where the next one comes at dawn gets nobody home: 東安國中→台塑 at half past nine had only
    /// that, with seven hours and a half at 大溪總站.
    func testTheLastBusIsNotTakenIntoANightAtAStop() throws {
        let planner = MultimodalPlanner(metadata: try Self.circle.get()), from = Coordinate(latitude: 24.91546, longitude: 121.25133), to = Coordinate(latitude: 24.92648, longitude: 121.37045)
        for time in ["2026-12-29T21:30", "2026-12-29T22:20"] {
            let trips = TripRanking.recommended(planner.plan(from: from, to: to, at: at(time)), estimates: .init(), at: at(time), limit: 3)
            XCTAssertFalse(trips.isEmpty, time)
            for trip in trips { XCTAssertEqual(TripRanking.assessment(trip, estimates: .init(), at: at(time)).strandedSeconds, 0, "\(time) \(trip.rides.map(\.route.name))") }
        }
    }
    /// 「末班已過」 at every stop past midnight: the first buses of the morning are the answer, not nothing.
    func testPastTheLastBusTheMorningIsPlanned() throws {
        let value = try Self.circle.get(), planner = MultimodalPlanner(metadata: value), night = at("2026-12-29T00:12")
        var gone: [String: Int] = [:]
        for stop in value.stops.values where stop.mode == .bus { gone["\(value.routes[stop.routeID]?.parentID ?? stop.routeID):\(stop.id)"] = -3 }
        let feed = EstimateFeed(seconds: gone, updatedAt: night)
        let trips = planner.plan(from: Coordinate(latitude: 25.1318, longitude: 121.7397), to: Coordinate(latitude: 25.1405, longitude: 121.7950), estimates: feed, at: night)
        let best = try XCTUnwrap(trips.first), timing = JourneyDuration(assessment: TripRanking.assessment(best, estimates: feed, at: night), riding: best.rideSeconds)
        XCTAssertGreaterThan(timing.morningSeconds, 3 * 3_600); XCTAssertLessThan(timing.tripSeconds, 75 * 60)
        // Beside a metro that opens at six, the buses of five o'clock are offered too, at every hour of the night.
        for time in ["2026-12-29T01:10", "2026-12-29T02:34", "2026-12-29T04:10"] {
            let night = at(time), feed = EstimateFeed(seconds: gone, updatedAt: night)
            let trips = planner.plan(from: Coordinate(latitude: 25.0612, longitude: 121.3680), to: Coordinate(latitude: 24.9892, longitude: 121.3134), estimates: feed, at: night)
            XCTAssertTrue(trips.contains { $0.rides.first?.route.mode == .bus && $0.forTheMorning }, "\(time) \(trips.map(\.id))")
            XCTAssertTrue(trips.contains { $0.rides.contains { $0.route.mode != .bus } }, time)
        }
    }
    /// Every timetable the regions name is in the app, whole and running on a weekday.
    func testEveryCountysTimetableShips() throws {
        var kept: [String: TransitMetadata] = [:]
        for source in RegionCatalog.shared.timetables {
            let value = try Self.city(source.id), own = Array(value.routes.values)
            XCTAssertFalse(own.isEmpty, source.id); XCTAssertTrue(own.allSatisfy { $0.id.hasPrefix(source.idPrefix) }, source.id)
            let running = own.filter { route in ["0", "1"].contains { direction in
                guard let service = route.servicePlans[direction]?.service(at: at("2026-12-29T10:00")) else { return false }
                return !service.rests && (!service.departures.isEmpty || service.headway != nil)
            } }
            XCTAssertGreaterThan(Double(running.count), Double(own.count) * 0.6, source.id)
            XCTAssertFalse(own.contains { $0.name.contains("→") || $0.name.isEmpty }, source.id)
            if ["ila", "thbx", "khh", "nan", "cha", "thbc"].contains(source.id) { kept[source.id] = value }
        }
        // 台北 to 宜蘭 by coach, from one region to the other; without the coaches there is no way.
        let home = try TransitMetadata().adding(XCTUnwrap(kept["ila"]), id: "ila"), taipei = Coordinate(latitude: 25.0478, longitude: 121.5170), yilan = Coordinate(latitude: 24.7546, longitude: 121.7581)
        XCTAssertTrue(MultimodalPlanner(metadata: home).plan(from: taipei, to: yilan, at: at("2026-12-29T09:00")).isEmpty)
        let coaches = MultimodalPlanner(metadata: home.adding(try XCTUnwrap(kept["thbx"]), id: "thbx")).plan(from: taipei, to: yilan, at: at("2026-12-29T09:00"))
        let ride = try XCTUnwrap(TripRanking.recommended(coaches, estimates: .init(), at: at("2026-12-29T09:00")).first { $0.rides.count == 1 })
        XCTAssertTrue((3_000...7_200).contains(ride.rideSeconds[0]), "\(ride.rideSeconds)")
        // 高雄 has no published times, only how often its buses run.
        let south = MultimodalPlanner(metadata: try XCTUnwrap(kept["khh"])).plan(from: Coordinate(latitude: 22.6060, longitude: 120.3384), to: Coordinate(latitude: 22.6690, longitude: 120.3020), at: at("2026-12-29T10:00"))
        let trip = try XCTUnwrap(south.first); XCTAssertEqual(TripRanking.assessment(trip, estimates: .init(), at: at("2026-12-29T10:00")).waits.first?.evidence, .headway)
        // In the hills of 南投 the quickest chain has a change that is too tight and its next bus comes hours later. The
        // trips a little slower are kept beside it, and so is a published bus more than an hour off, not five hours' wait.
        let hills = try TransitMetadata().adding(["nan", "cha", "thbc"].map { ($0, try XCTUnwrap(kept[$0])) }), planner = MultimodalPlanner(metadata: hills)
        for hour in ["08:00", "09:00", "10:00", "11:00"] {
            let date = at("2026-12-29T" + hour)
            let trips = planner.plan(from: Coordinate(latitude: 23.878857, longitude: 120.765832), to: Coordinate(latitude: 23.955955, longitude: 120.941364), at: date)
            let best = try XCTUnwrap(TripRanking.recommended(trips, estimates: .init(), at: date).first)
            XCTAssertLessThan(TripRanking.assessment(best, estimates: .init(), at: date).elapsedSeconds, 5 * 3_600, hour)
        }
    }
}
#endif

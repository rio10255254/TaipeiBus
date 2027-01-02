import XCTest
@testable import TransitCore

/// What the planner's searches write down: they run on several threads at once.
private final class Notes<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: Value
    init(_ value: Value) { kept = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return kept }
    func note(_ change: (inout Value) -> Void) { lock.lock(); defer { lock.unlock() }; change(&kept) }
}

final class TrainTripPlannerTests: XCTestCase {
    private static let shared: (metadata: TransitMetadata, rail: RailPlanner, city: MultimodalPlanner) = {
        let test = URL(fileURLWithPath: #filePath), app = test.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("TaipeiBus")
        var metadata = TransitMetadata()
        try! MetroNetwork(data: Data(contentsOf: app.appendingPathComponent("MetroNetwork.json"))).attach(to: &metadata)
        RailPlannerTests.network.attach(to: &metadata)
        return (metadata, RailPlannerTests.planner, MultimodalPlanner(metadata: metadata))
    }()
    private let taipei101 = Coordinate(latitude: 25.0340, longitude: 121.5645)
    private let pier2 = Coordinate(latitude: 22.6203, longitude: 120.2817)          // 駁二, by 鹽埕埔 and the light rail
    private let taichungPark = Coordinate(latitude: 24.1456, longitude: 120.6838)
    private let sunMoonLake = Coordinate(latitude: 23.8650, longitude: 120.9116)
    private func at(_ time: String) -> Date { ISO8601DateFormatter().date(from: "2026-12-25T\(time):00+08:00")! }
    private func plan(_ from: Coordinate, _ to: Coordinate, _ time: String, deadline: Date? = nil, now: Bool = true, calls: ((Int) -> Void)? = nil) -> [TransitTrip] {
        let s = Self.shared; let count = Notes(0)
        let trips = TrainTripPlanner(rail: s.rail, metadata: s.metadata).plan(from: from, to: to, at: at(time), deadline: deadline, now: now) { a, b, date, _ in
            count.note { $0 += 1 }; return s.city.plan(from: a, to: b, at: date)
        }
        calls?(count.value); return trips
    }

    func testTheMetroTakesRidersToTheHighSpeedTrainAndOnFromIt() throws {
        var planned = 0
        let trips = plan(taipei101, pier2, "09:00") { planned = $0 }
        let best = try XCTUnwrap(trips.first)
        XCTAssertEqual(best.trainFamily, "hsr")
        let index = try XCTUnwrap(best.trainIndexes.first)
        XCTAssertGreaterThan(index, 0); XCTAssertLessThan(best.trainIndexes.last!, best.rides.count - 1)
        XCTAssertTrue(best.rides[..<index].allSatisfy { $0.route.mode == .metro })
        XCTAssertEqual(best.rides[best.trainIndexes.last!].alighting.stationID, "rail:THSR:1070")
        XCTAssertTrue(best.rides.last!.boarding.stationID.contains("KRTC") || best.rides.last!.boarding.stationID.contains("KLRT"))
        XCTAssertTrue(best.drives.isEmpty)
        // 台鐵 is offered beside it, and only the stations good trains use were planned for real.
        XCTAssertTrue(trips.contains { $0.trainFamily == "express" })
        XCTAssertLessThanOrEqual(planned, 8)
        XCTAssertFalse(best.later.isEmpty)
        for (a, b) in zip([best] + best.later, best.later) { XCTAssertGreaterThan(b.rides[b.trainIndexes[0]].train!.departure, a.rides[a.trainIndexes[0]].train!.departure) }
    }

    /// Two trains to the same station hours apart: the local bus on from it is the one that meets each of them.
    func testTheWayOnFromTheStationIsPlannedForEachTrainsOwnArrival() throws {
        let s = Self.shared, pier2 = pier2; let asked = Notes<[String: Set<Date>]>([:])
        let trips = TrainTripPlanner(rail: s.rail, metadata: s.metadata).plan(from: taipei101, to: pier2, at: at("09:00")) { a, b, date, _ in
            if b == pier2 { asked.note { $0["\(a.latitude),\(a.longitude)", default: []].insert(date) } }
            return s.city.plan(from: a, to: b, at: date)
        }
        for trip in trips where trip.trainIndexes.last! < trip.rides.count - 1 {
            let train = trip.rides[trip.trainIndexes.last!], place = train.alighting.coordinate, arrival = train.train!.arrival
            let times = asked.value.filter { key, _ in
                let v = key.split(separator: ",").compactMap { Double($0) }
                return Coordinate(latitude: v[0], longitude: v[1]).distance(to: place) < 300
            }.flatMap(\.value)
            XCTAssertTrue(times.contains { abs($0.timeIntervalSince(arrival)) < 300 }, "\(train.route.name) arrives \(arrival), planned at \(times)")
        }
        XCTAssertGreaterThanOrEqual(trips.count, 2)
    }
    /// 清境 is 45 km from 花蓮 as the crow flies and hours over the mountains: no car is offered for that.
    func testNoLongDriveOverTheMountainsIsOffered() {
        let qingjing = Coordinate(latitude: 24.0560, longitude: 121.1630)
        for trip in plan(taipei101, qingjing, "09:00") {
            for ends in [(trip.drives.contains(0), trip.accessDistance), (trip.drives.contains(trip.rides.count), trip.egressDistance)] where ends.0 {
                XCTAssertLessThanOrEqual(ends.1, TrainTripPlanner.longestDrive, trip.id)
            }
        }
        let near = RailPlanner.candidates(near: Coordinate(latitude: 23.5100, longitude: 120.8030), network: Self.shared.rail.network)
        XCTAssertTrue(near.contains { $0.station.name == "嘉義" && $0.station.isHighSpeed }, "阿里山's coaches meet the trains at 嘉義")
        XCTAssertTrue(near.contains { $0.station.name == "嘉義" && !$0.station.isHighSpeed })
    }
    func testLongTimesReadInHours() {
        XCTAssertEqual(AppText.about(46, language: .traditionalChinese), "約 46 分鐘")
        XCTAssertEqual(AppText.about(207, language: .traditionalChinese), "約 3 小時 27 分")
        XCTAssertEqual(AppText.about(120, language: .traditionalChinese), "約 2 小時")
        XCTAssertEqual(AppText.minutes(119, language: .english), "1 h 59 min")
    }
    func testLeavingByTheTimeShownStillCatchesTheTrain() throws {
        let trip = try XCTUnwrap(plan(taipei101, pier2, "09:00", now: false).first), date = at("09:00")
        func timing(_ date: Date) -> JourneyDuration {
            JourneyDuration(assessment: TripRanking.assessment(trip, estimates: .init(), at: date), riding: trip.rideSeconds)
        }
        let now = timing(date), leave = try XCTUnwrap(now.leaveBy(trip.rides))
        XCTAssertGreaterThanOrEqual(leave, date); XCTAssertNotNil(now.spareMinutes(trip.rides))
        let last = TripRanking.assessment(trip, estimates: .init(), at: leave)
        XCTAssertFalse(last.unavailable)
        XCTAssertEqual(last.elapsedSeconds + leave.timeIntervalSince(date), now.totalSeconds, accuracy: 90)
    }
    func testEveryPartOfTheTripAddsUp() throws {
        for (from, to) in [(taipei101, pier2), (pier2, taipei101), (taipei101, taichungPark), (taichungPark, sunMoonLake)] {
            for trip in plan(from, to, "10:20") {
                XCTAssertEqual(trip.rideSeconds.count, trip.rides.count)
                XCTAssertEqual(trip.walkingDistances.count, trip.rides.count + 1)
                XCTAssertEqual(trip.planningWalkSeconds.count, trip.rides.count + 1)
                let timing = TripRanking.assessment(trip, estimates: .init(), at: at("10:20"))
                XCTAssertFalse(timing.unavailable, trip.id)
                // Arriving is the last train's arrival and the way on from it, never a guess about the train.
                let last = trip.trainIndexes.last!
                let arrival = trip.rides[last].train!.arrival.timeIntervalSince(at("10:20"))
                XCTAssertGreaterThanOrEqual(timing.elapsedSeconds, arrival)
                for index in trip.trainIndexes { XCTAssertEqual(timing.waits[index].evidence, .timetable); XCTAssertGreaterThanOrEqual(timing.waits[index].seconds, 0) }
            }
        }
    }

    func testAMissedTrainMakesTheTripUnusableRatherThanLate() throws {
        let trip = try XCTUnwrap(plan(taipei101, pier2, "09:00").first), train = trip.rides[trip.trainIndexes[0]].train!
        XCTAssertFalse(TripRanking.assessment(trip, estimates: .init(), at: at("09:00")).unavailable)
        XCTAssertTrue(TripRanking.assessment(trip, estimates: .init(), at: train.departure.addingTimeInterval(-300)).unavailable)
        XCTAssertFalse(TripRanking.recommended([trip] + trip.later, estimates: .init(), at: train.departure.addingTimeInterval(-300)).contains { $0.id == trip.id })
    }

    func testWithoutLocalTransitTheStationIsReachedByCar() throws {
        let trip = try XCTUnwrap(plan(taipei101, sunMoonLake, "09:00").first)
        XCTAssertEqual(trip.drives, [trip.rides.count])
        XCTAssertEqual(trip.planningWalkSeconds.last!, TrainTripPlanner.driveSeconds(trip.egressDistance) + trip.rides.last!.alightingAccessSeconds, accuracy: 0.1)
    }

    func testArrivingByATimeLeavesAsLateAsItCan() throws {
        let deadline = at("15:00")
        let trip = try XCTUnwrap(plan(taipei101, pier2, "08:00", deadline: deadline, now: false).first)
        let arrival = trip.rides[trip.trainIndexes.last!].train!.arrival
        XCTAssertLessThan(arrival, deadline); XCTAssertGreaterThan(arrival, at("13:30"))
    }

    /// Tonight and tomorrow, both on the fixture's timetable.
    private static let twoDays: RailPlanner = {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/rail-2026-12-25.json")
        let text = try! String(contentsOf: file, encoding: .utf8)
        return RailPlanner(network: RailPlannerTests.network, timetables: ["2026-12-25", "2026-12-26"].map {
            try! RailTimetable(data: Data(text.replacingOccurrences(of: "\"2026-12-25\"", with: "\"\($0)\"").utf8))
        })
    }()
    private let raohe = Coordinate(latitude: 25.0500, longitude: 121.5700)          // 松山
    private let cultureCentre = Coordinate(latitude: 22.6303, longitude: 120.3177)  // 高雄文化中心
    private func night(_ from: Coordinate, _ to: Coordinate, _ time: String) -> [TransitTrip] {
        TrainTripPlanner(rail: Self.twoDays, metadata: Self.shared.metadata).plan(from: from, to: to, at: at(time)) { a, b, date, _ in Self.shared.city.plan(from: a, to: b, at: date) }
    }
    private func duration(_ trip: TransitTrip, _ time: String) -> JourneyDuration {
        JourneyDuration(assessment: TripRanking.assessment(trip, estimates: .init(), at: at(time)), riding: trip.rideSeconds)
    }
    func testAfterTheLastTrainTheFirstOfTheMorningIsOfferedNotANightAroundTheIsland() throws {
        for from in [raohe, taipei101] {
            let trips = night(from, cultureCentre, "22:50"), best = try XCTUnwrap(trips.first)
            XCTAssertEqual(best.trainFamily, "hsr")
            let morning = at("22:50").addingTimeInterval(6 * 3_600)
            for trip in trips {
                XCTAssertGreaterThan(trip.rides[trip.trainIndexes[0]].train!.departure, morning, trip.id)
                let trains = trip.trainIndexes.map { trip.rides[$0].train! }
                for (a, b) in zip(trains, trains.dropFirst()) { XCTAssertLessThan(b.departure.timeIntervalSince(a.arrival), 9_000) }
            }
        }
    }
    func testANightTrainStaysWhereItIsTheWayToGo() throws {
        let trip = try XCTUnwrap(night(raohe, Coordinate(latitude: 22.7937, longitude: 121.1231), "22:50").first)
        XCTAssertLessThan(trip.rides[trip.trainIndexes.last!].train!.arrival, at("22:50").addingTimeInterval(8 * 3_600), "台東 is reached during the night")
    }
    func testTheTripIsAsLongAsFromSettingOutToArriving() throws {
        for (time, trips) in [("22:50", night(raohe, cultureCentre, "22:50")), ("09:00", plan(taipei101, pier2, "09:00"))] {
            for trip in trips {
                let timing = duration(trip, time), leave = try XCTUnwrap(timing.leaveBy(trip.rides)), arrive = at(time).addingTimeInterval(timing.totalSeconds)
                XCTAssertEqual(arrive.timeIntervalSince(leave), timing.tripSeconds, accuracy: 1)
                XCTAssertGreaterThanOrEqual(arrive, trip.rides[trip.trainIndexes.last!].train!.arrival)
                XCTAssertEqual(timing.components.reduce(0) { $0 + $1.seconds }, timing.tripSeconds, accuracy: 1)
                let times = try XCTUnwrap(timing.rideTimes(walking: trip.planningWalkSeconds, riding: trip.rideSeconds)), first = trip.trainIndexes[0]
                XCTAssertGreaterThanOrEqual(times[0].board, timing.idleSeconds)
                XCTAssertEqual(times[first].board, trip.rides[first].train!.departure.timeIntervalSince(at(time)), accuracy: 1)
            }
        }
        let late = duration(try XCTUnwrap(night(raohe, cultureCentre, "22:50").first), "22:50")
        XCTAssertLessThan(late.tripSeconds, 4 * 3_600, "The night at home is not part of the trip")
        XCTAssertGreaterThan(late.totalSeconds, 8 * 3_600); XCTAssertEqual(late.unknownWaits, 0)
    }

    func testOutsideTheTimetableNothingIsPromised() {
        let s = Self.shared
        XCTAssertTrue(TrainTripPlanner(rail: s.rail, metadata: s.metadata).plan(from: taipei101, to: pier2, at: at("09:00").addingTimeInterval(86_400 * 3)) { _, _, _, _ in [] }.isEmpty)
    }

    func testRidesShowTheTrainItsStationsAndItsFare() throws {
        let trip = try XCTUnwrap(plan(taipei101, pier2, "09:00").first), ride = trip.rides[trip.trainIndexes[0]], train = try XCTUnwrap(ride.train)
        XCTAssertEqual(ride.stops.count, train.arrivals.count)
        XCTAssertEqual(ride.boarding.name, "台北"); XCTAssertEqual(train.fare, 1490)
        XCTAssertTrue(ride.route.name.hasPrefix("高鐵 "))
        let length = zip(ride.coordinates, ride.coordinates.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
        XCTAssertEqual(length, 339_000, accuracy: 8_000)
        XCTAssertGreaterThanOrEqual(FareTable.shared.estimate(trip.rides, metadata: Self.shared.metadata)?.total ?? 0, 1490)
    }
}

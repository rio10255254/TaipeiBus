import XCTest
@testable import TransitCore

final class MetroWaitEstimateTests: XCTestCase {
    private func network() throws -> MetroNetwork {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try MetroNetwork(data: Data(contentsOf: root.appendingPathComponent("TaipeiBus/MetroNetwork.json")))
    }
    private func taipei(_ text: String) -> Date {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Taipei"); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: text)!
    }
    private func ride(_ metro: MetroNetwork, from: String, to: String, at date: Date) throws -> TransitRide {
        var metadata = TransitMetadata(); metro.attach(to: &metadata)
        let a = try XCTUnwrap(metro.stations.first { $0.code == from }), b = try XCTUnwrap(metro.stations.first { $0.code == to })
        let trips = MultimodalPlanner(metadata: metadata).plan(from: a.coordinate, to: b.coordinate, maximumWalk: 200, limit: 6, at: date)
        return try XCTUnwrap(trips.first { $0.rides.count == 1 }?.rides.first)
    }

    private let station = Coordinate(latitude: 25.0478, longitude: 121.5170), neihu = Coordinate(latitude: 25.0837, longitude: 121.5944)
    private func trips(at date: Date) throws -> [(trip: TransitTrip, timing: JourneyDuration)] {
        var metadata = TransitMetadata(); try network().attach(to: &metadata)
        return MultimodalPlanner(metadata: metadata).plan(from: station, to: neihu, at: date).map {
            ($0, JourneyDuration(assessment: TripRanking.assessment($0, estimates: .init(), at: date), riding: $0.rideSeconds))
        }
    }
    func testAtNightTheFirstMetroOfTheMorningIsOffered() throws {
        let metro = try network()
        for time in ["00:42:00", "01:30:00", "02:34:00", "03:00:00", "04:10:00", "05:05:00"] {
            let date = taipei("2026-10-07 " + time), found = try trips(at: date)
            XCTAssertFalse(found.isEmpty, time)
            for (trip, timing) in found {
                // Said to be of the morning, or the app takes it for a wait of hours at the gates and leaves only a taxi.
                XCTAssertTrue(trip.forTheMorning || (timing.waits.first?.seconds ?? 0) <= 5_400, "\(time) \(trip.id)")
                XCTAssertEqual(timing.unknownWaits, 0); XCTAssertEqual(timing.strandedSeconds, 0, "\(time) \(trip.id)")
                XCTAssertLessThan(timing.tripSeconds, 100 * 60, "The night at home is not part of the trip")
                for (ride, clock) in zip(trip.rides, try XCTUnwrap(timing.rideTimes(walking: trip.planningWalkSeconds, riding: trip.rideSeconds))) {
                    XCTAssertTrue(metro.isOperating(routeID: ride.route.id, direction: ride.direction, stationID: ride.boarding.stationID,
                        at: date.addingTimeInterval(clock.board + 30)), "\(time): \(ride.route.name) is boarded before it opens")
                }
                let leave = try XCTUnwrap(timing.leaveBy(trip.rides))
                XCTAssertGreaterThan(leave, taipei("2026-10-07 05:00:00")); XCTAssertLessThan(leave, taipei("2026-10-07 06:30:00"))
            }
        }
    }
    func testFirstAndLastTrainsAreSaidOnlyNearThem() throws {
        for (first, last) in [("06:03", "00:21"), ("06:10", "23:50")] {
            let window = try XCTUnwrap(BusServiceWindow(first: first, last: last))
            XCTAssertEqual(window.firstClock, first); XCTAssertEqual(window.lastClock, last)
            for (time, near) in ["05:00": true, "06:20": true, "09:00": false, "18:00": false, "22:00": false, "23:00": true, "00:15": true, "02:00": true] {
                XCTAssertEqual(window.nearsEdge(at: taipei("2026-10-07 " + time + ":00")), near, "\(first)–\(last) at \(time)")
            }
        }
    }
    func testAWalkPastMidnightAndTheLastTrainEndsAtTheFirstOfTheMorning() throws {
        let metro = try network(), day = taipei("2026-10-07 00:00:00")
        for line in metro.lines {
            let pattern = try XCTUnwrap(metro.patterns.first { $0.lineID == line.id }), from = pattern.stationIDs[0]
            // The last train of any kind: the airport line's last ones stop short of the end.
            let last = try XCTUnwrap(metro.patterns.filter { $0.lineID == line.id && $0.direction == pattern.direction && $0.stationIDs.dropLast().contains(from) }
                .compactMap { metro.boardingWindow(routeID: $0.id, direction: $0.direction, stationID: from)?.lastMinute }.max { ($0 < 180 ? $0 + 1_440 : $0) < ($1 < 180 ? $1 + 1_440 : $1) })
            // Ten minutes before it, with half an hour to walk.
            let date = day.addingTimeInterval(Double(last * 60) - 600)
            let service = metro.combinedService(routeID: pattern.id, direction: pattern.direction, from: from, to: pattern.stationIDs[1], at: date.addingTimeInterval(1_800))
            let timing = TripRanking.assess(riding: [120], walking: [1_800, 0], arrivals: [nil], services: [service], at: date)
            XCTAssertEqual(timing.unknownWaits, 0, line.id)
            // The boat to Cijin sails until two and again at five.
            XCTAssertGreaterThan(timing.waits[0].seconds, (line.mode == .ferry ? 2 : 3) * 3_600, line.id); XCTAssertLessThan(timing.waits[0].seconds, (line.mode == .gondola ? 12 : 9) * 3_600, line.id)
        }
    }
    func testTheEarlyTrainToTheAirportIsOfferedAtNight() throws {
        var metadata = TransitMetadata(); try network().attach(to: &metadata)
        let date = taipei("2026-10-07 02:00:00")
        let best = try XCTUnwrap(MultimodalPlanner(metadata: metadata).plan(from: station, to: .init(latitude: 25.0806, longitude: 121.2386), at: date).first)
        XCTAssertEqual(best.rides.map(\.route.parentID), ["metro:TYMC:AE"])
        let timing = JourneyDuration(assessment: TripRanking.assessment(best, estimates: .init(), at: date), riding: best.rideSeconds)
        XCTAssertLessThan(try XCTUnwrap(timing.leaveBy(best.rides)), taipei("2026-10-07 05:30:00"), "The first express leaves at 05:30")
    }
    func testNoLineOpensByDay() throws {
        let metro = try network(), zoo = Coordinate(latitude: 24.9983, longitude: 121.5794)
        // Neither the gondola at nine, the hourly trains to 環北 at one nor the last trains to the airport at eleven.
        for time in ["08:10:00", "12:30:00", "19:00:00", "21:00:00"] { for place in [station, zoo] {
            XCTAssertTrue(metro.morningOpenings(near: place, within: 5_000, at: taipei("2026-10-07 " + time)).isEmpty, time)
        } }
        XCTAssertEqual(metro.morningOpenings(near: station, within: 5_000, at: taipei("2026-10-07 02:00:00")).first, taipei("2026-10-07 05:30:00"))
    }
    func testByDayAndBeforeTheLastTrainNothingIsPutOffToTheMorning() throws {
        for time in ["2026-10-07 08:00:00", "2026-10-07 14:00:00", "2026-10-07 23:30:00"] {
            let found = try trips(at: taipei(time))
            XCTAssertFalse(found.isEmpty)
            for (_, timing) in found { XCTAssertEqual(timing.morningSeconds, 0); XCTAssertLessThan(timing.totalSeconds, 2 * 3_600) }
        }
    }

    func testPublishedZeroHeadwayMeansTheShortTurnIsNotRunning() throws {
        let metro = try network()
        // Weekday 23:30: the Beitou–Daan short turn is published with a 0-minute headway.
        let late = taipei("2026-10-07 23:30:00")
        let shortTurn = try XCTUnwrap(metro.patterns.first { $0.id == "metro:TRTC:R-2" })
        XCTAssertNil(metro.activeHeadway(shortTurn, at: late))
        XCTAssertNil(metro.service(routeID: "metro:TRTC:R-2", direction: shortTurn.direction, at: late)?.headway)
    }

    func testSharedTrunkCombinesFullAndShortTurnTrains() throws {
        let metro = try network()
        let peak = taipei("2026-10-07 08:00:00")
        let full = try XCTUnwrap(metro.patterns.first { $0.id == "metro:TRTC:BL-1" && $0.direction == "0" })
        let single = try XCTUnwrap(metro.activeHeadway(full, at: peak))
        // Two stations every Bannan line train serves.
        let from = full.stationIDs[full.stationIDs.count / 2], to = full.stationIDs[full.stationIDs.count / 2 + 2]
        let combined = try XCTUnwrap(metro.combinedService(routeID: full.id, direction: "0", from: from, to: to, at: peak)?.headway)
        XCTAssertLessThan(combined.midpoint, (single.lower + single.upper) / 2,
                          "Short-turn trains on the trunk must shorten the expected wait")
        // Beyond the short-turn terminus only the full-length service counts.
        let terminal = full.stationIDs.last!
        let beyond = try XCTUnwrap(metro.combinedService(routeID: full.id, direction: "0", from: full.stationIDs[0], to: terminal, at: peak)?.headway)
        XCTAssertGreaterThanOrEqual(beyond.midpoint, combined.midpoint)
    }

    func testOfficialFeedRowsResolveToStationsDirectionsAndShortTurns() throws {
        let metro = try network()
        let received = taipei("2026-10-08 13:16:21")
        let json = """
        [{"Station":"士林站","StationEn":"Shilin","Destination":"大安站","DestinationEn":"DAAN","UpdateTime":"20261008131602"},
         {"Station":"台北車站","StationEn":"TaipeiMainStation","Destination":"南港展覽館站","DestinationEn":"Exhibition Center","UpdateTime":"20261008131608"},
         {"Station":"台北101/世貿站","StationEn":"Taipei 101/World Trade Center","Destination":"淡水站","DestinationEn":"Tamsui","UpdateTime":"20261008131542"},
         {"Station":"不存在站","StationEn":"Nowhere","Destination":"淡水站","DestinationEn":"Tamsui","UpdateTime":"20261008131542"},
         {"Station":"士林站","StationEn":"Shilin","Destination":"淡水站","DestinationEn":"Tamsui","UpdateTime":"20261008100000"}]
        """
        let events = try MetroPlatformFeed.parse(Data("\u{FEFF}".utf8) + Data(json.utf8), network: metro, serverDate: received, receivedAt: received)
        XCTAssertEqual(events.count, 3, "Unknown stations and stale rows are dropped")
        let shilin = try XCTUnwrap(events.first { metro.station($0.stationID)?.name == "士林" })
        XCTAssertEqual(shilin.patternID, "metro:TRTC:R-2", "A Daan-bound train is the short-turn service")
        XCTAssertEqual(shilin.observedAt.timeIntervalSince(received), -19, accuracy: 0.5)
        let main = try XCTUnwrap(events.first { metro.station($0.stationID)?.name == "台北車站" })
        XCTAssertTrue(main.patternID.hasPrefix("metro:TRTC:BL"))
    }

    func testASightingUpstreamPredictsTheTrainAtTheRidersStation() throws {
        let metro = try network()
        let now = taipei("2026-10-08 13:20:00")
        let trip = try ride(metro, from: "BL12", to: "BL18", at: now)
        let pattern = try XCTUnwrap(metro.pattern(trip.route.id, direction: trip.direction))
        let board = try XCTUnwrap(pattern.stationIDs.firstIndex(of: trip.boarding.stationID))
        XCTAssertGreaterThan(board, 2)
        let upstream = pattern.stationIDs[board - 2]
        let sighting = MetroPlatformEvent(stationID: upstream, patternID: pattern.id, direction: trip.direction,
                                          observedAt: now.addingTimeInterval(-30))
        let run = try XCTUnwrap(metro.ridingSeconds(routeID: pattern.id, direction: trip.direction, from: upstream, to: trip.boarding.stationID))
        let estimate = try XCTUnwrap(MetroPlatformFeed.nextArrival(ride: trip, events: [sighting], network: metro, at: now, longestGap: 600))
        XCTAssertEqual(estimate.seconds, run + (pattern.dwellSeconds[board - 2] > 0 ? pattern.dwellSeconds[board - 2] : 25) - 30, accuracy: 1)
        XCTAssertFalse(estimate.entering)
        // The same train entering the rider's own station.
        let here = MetroPlatformEvent(stationID: trip.boarding.stationID, patternID: pattern.id, direction: trip.direction, observedAt: now.addingTimeInterval(-10))
        // A train turning back at 北投 arrives for 北投, not for 淡水, though both leave the same platform.
        let minquan = try XCTUnwrap(metro.stations.first { $0.code == "R13" }).id
        let short = MetroPlatformEvent(stationID: minquan, patternID: "metro:TRTC:R-2", direction: "0", observedAt: now)
        for (service, arrives) in [("metro:TRTC:R-1", false), ("metro:TRTC:R-2", true)] {
            let terminus = metro.pattern(service, direction: "0")?.stationIDs.last
            XCTAssertEqual(MetroPlatformFeed.nextArrival(routeID: service, direction: "0", boardingStationID: minquan,
                alightingStationID: terminus, events: [short], network: metro, at: now, longestGap: 600) != nil, arrives, service)
        }
        let entering = try XCTUnwrap(MetroPlatformFeed.nextArrival(ride: trip, events: [here], network: metro, at: now, longestGap: 600))
        XCTAssertTrue(entering.entering); XCTAssertEqual(entering.seconds, 0)
        // Trains already past the station, opposite-direction trains and far-off sightings never count.
        let past = MetroPlatformEvent(stationID: pattern.stationIDs[board + 1], patternID: pattern.id, direction: trip.direction, observedAt: now)
        let opposite = MetroPlatformEvent(stationID: upstream, patternID: pattern.id, direction: trip.direction == "0" ? "1" : "0", observedAt: now)
        XCTAssertNil(MetroPlatformFeed.nextArrival(ride: trip, events: [past, opposite], network: metro, at: now, longestGap: 600))
        let far = MetroPlatformEvent(stationID: pattern.stationIDs[0], patternID: pattern.id, direction: trip.direction, observedAt: now)
        XCTAssertNil(MetroPlatformFeed.nextArrival(ride: trip, events: [far], network: metro, at: now, longestGap: 60),
                     "Beyond one headway an unseen earlier train is likely; fall back to the headway estimate")
    }

    func testMemoryDropsOldSightingsAndDuplicates() {
        let now = Date()
        let a = MetroPlatformEvent(stationID: "s", patternID: "p", direction: "0", observedAt: now.addingTimeInterval(-30))
        let duplicate = MetroPlatformEvent(stationID: "s", patternID: "p", direction: "0", observedAt: now.addingTimeInterval(-25))
        let old = MetroPlatformEvent(stationID: "t", patternID: "p", direction: "0", observedAt: now.addingTimeInterval(-3600))
        XCTAssertEqual(MetroPlatformFeed.merge([old, a], [duplicate], at: now), [a])
    }
}

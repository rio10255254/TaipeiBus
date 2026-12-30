import XCTest
@testable import TransitCore

/// Taipei Metro's own departures of every platform, short services included.
final class TaipeiTimetableTests: XCTestCase {
    private static let metro = try! MetroNetwork(data: Data(contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("TaipeiBus/MetroNetwork.json")))
    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    private func service(_ route: String, _ direction: String, _ from: String, _ to: String?, _ time: String) -> BusDayService? {
        Self.metro.combinedService(routeID: "metro:TRTC:" + route, direction: direction, from: "metro:TRTC:" + from, to: to.map { "metro:TRTC:" + $0 }, at: date(time))
    }

    func testAPlatformHasTheDaysTrainsOnlyOnceAndInOrder() throws {
        for (route, direction, station) in [("R-1", "1", "R28"), ("R-1", "1", "R16"), ("BL-1", "0", "BL11"), ("G-1", "0", "G10"), ("O-1", "0", "O06")] {
            let trains = try XCTUnwrap(service(route, direction, station, nil, "2026-12-28T10:20:00+08:00")).departures
            XCTAssertGreaterThan(trains.count, 100, station)
            XCTAssertEqual(trains, Array(Set(trains)).sorted(), station)
        }
    }
    func testShortServicesCountOnlyAsFarAsTheyGo() throws {
        // Many of the trains north from 大安 turn back at 北投.
        let time = "2026-12-28T10:20:00+08:00"
        let beitou = try XCTUnwrap(service("R-1", "0", "R05", "R22", time)), tamsui = try XCTUnwrap(service("R-1", "0", "R05", "R28", time))
        XCTAssertGreaterThan(beitou.departures.count, tamsui.departures.count + 40)
        XCTAssertEqual(Set(tamsui.departures.filter { $0 < 1_440 }).subtracting(beitou.departures), [], "Those of tomorrow are only the first few")
    }
    func testJustMissingAFrequentTrainCostsMinutesNotTheTrip() throws {
        // A bus that may come up to a quarter of an hour late, then the metro every few minutes.
        let trains = BusDayService(window: .init(firstMinute: 360, lastMinute: 1_440), headway: .init(lowerSeconds: 480, upperSeconds: 600),
                                   departures: Array(stride(from: 600, to: 720, by: 9)), atStop: true)
        let bus = BusDayService(headway: .init(lowerSeconds: 900, upperSeconds: 1_800))
        func assess(_ metro: BusDayService) -> TripAssessment {
            TripRanking.assess(riding: [900, 600], walking: [60, 60, 60], arrivals: [nil, nil], services: [bus, metro], ridingSpreads: [300, 30],
                at: date("2026-12-28T10:00:00+08:00"), boardingBuffers: [60, 180])
        }
        let value = assess(trains)
        XCTAssertLessThanOrEqual(value.waits[1].seconds, 600 + 60)
        XCTAssertGreaterThan(value.upperSeconds, value.elapsedSeconds + 300, "The bus may still be late")
        // One an hour is another matter: the rider has to count on the one caught even then.
        var hourly = trains; hourly.departures = [630, 690]
        XCTAssertGreaterThan(assess(hourly).elapsedSeconds, value.elapsedSeconds)
        XCTAssertFalse(hourly.followedSoon(secondsOfDay: 36_600)); XCTAssertTrue(trains.followedSoon(secondsOfDay: 36_600))
    }
    func testTheWaitIsForARealTrain() throws {
        let service = try XCTUnwrap(service("R-1", "1", "R28", nil, "2026-12-28T10:20:00+08:00"))
        let wait = BoardingTime.wait(official: nil, readyAt: 2_400, buffer: 180, service: service, secondsOfDay: 37_200)
        XCTAssertEqual(wait.evidence, .timetable)
        XCTAssertTrue(service.departures.contains(Int((37_200 + 2_400 + wait.seconds) / 60)))
        XCTAssertLessThanOrEqual(wait.seconds, 660)
    }
}

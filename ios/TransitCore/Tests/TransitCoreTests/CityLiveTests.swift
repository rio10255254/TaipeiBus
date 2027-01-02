import XCTest
@testable import TransitCore

/// Arrivals outside Taipei and the railway's delays, as the shared relay hands them over.
final class CityLiveTests: XCTestCase {
    private func feed(_ rows: [String]) -> Data { Data(#"{"EssentialInfo":{"UpdateTime":"2026-12-25T00:00:00+08:00"},"BusInfo":[\#(rows.joined(separator: ","))]}"#.utf8) }
    /// Five stops each way; the fourth has the name of the first. `variant` is the app's own number of the bus.
    private func city(_ source: String, parent: String, variant: String) throws -> TransitMetadata {
        let route = #"{"Id":"\#(parent)","pathAttributeId":"\#(variant)","nameZh":"19","pathAttributeName":"19","departureZh":"甲","destinationZh":"戊","goDepartures":[360,720,1200],"goFirstBusTime":"0600","goLastBusTime":"2000","backDepartures":[380,740,1220],"backFirstBusTime":"0620","backLastBusTime":"2020"}"#
        var stops: [String] = [], paths: [String] = []
        for direction in 0...1 { for (index, name) in ["甲", "乙", "丙", "甲", "戊"].enumerated() {
            let id = "\(variant):\(direction):\(index + 1)"
            stops.append(#"{"Id":"\#(id)","routeId":"\#(variant)","nameZh":"\#(name)","goBack":"\#(direction)","seqNo":\#(index + 1),"latitude":23.0,"longitude":\#(120.2 + Double(index) * 0.005),"stopLocationId":"S-\#(name)"}"#)
            paths.append(#"{"pathAttributeId":"\#(variant)","stopId":"\#(id)","sequenceNo":\#(direction * 5 + index + 1)}"#)
        } }
        return try FeedDecoder.metadata(sources: [(source: source, feeds: ["GetRoute": feed([route]), "GetStop": feed(stops), "GetPathDetail": feed(paths)])])
    }
    private let now = ISO8601DateFormatter().date(from: "2026-12-29T10:00:00+08:00")!
    private func answer(_ rows: String, at: Date? = nil) -> Data { Data(#"{"at":\#(Int((at ?? now).timeIntervalSince1970)),"rows":[\#(rows)]}"#.utf8) }

    func testABoardInACountyNamesItsBuses() throws {
        let metadata = try city("tnn", parent: "TNN10019", variant: "TNN100190"), station = try XCTUnwrap(metadata.stations["S-乙"])
        let rows = StationArrival.rows(station: station, metadata: metadata, snapshot: TransitSnapshot(), now: now)
        XCTAssertEqual(rows.count, 2); XCTAssertTrue(rows.allSatisfy { $0.route?.name == "19" && $0.scheduled != nil })
    }
    func testLiveTimesStandInForTheTimetable() throws {
        let metadata = try city("tnn", parent: "TNN10019", variant: "TNN100190"), station = try XCTUnwrap(metadata.stations["S-乙"])
        let stops = station.stopIDs.compactMap { metadata.stops[$0] }, said = Int(now.timeIntervalSince1970) - 30
        XCTAssertEqual(CityLiveQuestion.about(stops, metadata: metadata), [.stop(city: "tnn", name: "乙")])
        // Way out and way back have numbers of their own there, and another bus of the same parent is not this one.
        let data = answer(#"["TNN10019","TNN100190",0,2,150,\#(said)],["TNN10019","TNN100191",1,2,600,\#(said)],["TNN10019","TNN1001A0",0,2,5,0]"#)
        let (at, arrivals) = try CityLiveFeed.arrivals(data), feed = CityLiveFeed.estimates(arrivals, at: at, stops: stops, metadata: metadata)
        XCTAssertEqual(feed.value(routeID: "TNN100190", stopID: "TNN100190:0:2", at: now), 120)
        XCTAssertEqual(feed.value(routeID: "TNN10019", stopID: "TNN100190:0:2", at: now.addingTimeInterval(20)), 100, "A trip asks by the shared number")
        XCTAssertEqual(feed.value(routeID: "TNN100190", stopID: "TNN100190:1:2", at: now), 570)
        let snapshot = TransitSnapshot(vehicles: [], estimates: feed)
        let rows = StationArrival.rows(station: station, metadata: metadata, snapshot: snapshot, now: now)
        XCTAssertEqual(rows.map(\.nextSeconds), [120, 570]); XCTAssertTrue(rows.allSatisfy { $0.scheduled == nil })
        // Two minutes without word, and the timetable is back.
        XCTAssertTrue(StationArrival.rows(station: station, metadata: metadata, snapshot: snapshot, now: now.addingTimeInterval(130)).allSatisfy { $0.scheduled != nil })
    }
    func testANameTwiceAlongTheRouteIsToldApart() throws {
        let metadata = try city("txg", parent: "TXG19", variant: "TXG19"), stops = metadata.stops.values.filter { $0.name == "甲" }
        func values(_ rows: String) throws -> [String: Int] { let (at, found) = try CityLiveFeed.arrivals(answer(rows)); return CityLiveFeed.estimates(found, at: at, stops: stops, metadata: metadata).seconds }
        XCTAssertEqual(try values(#"["TXG19","TXG19",0,1,60,0],["TXG19","TXG19",0,4,500,0]"#), ["TXG19:TXG19:0:1": 60, "TXG19:TXG19:0:4": 500])
        XCTAssertEqual(try values(#"["TXG19","TXG19",0,0,60,0]"#), [:], "Which of the two is not said")
        XCTAssertEqual(try values(#"["TXG19","TXG19",0,1,-1,0],["TXG19","TXG19",1,1,-3,0]"#), ["TXG19:TXG19:1:1": -3], "Not yet left: the timetable knows more")
        XCTAssertEqual(try values(#"["TXG19","TXG19",0,1,60,\#(Int(now.timeIntervalSince1970) - 900)]"#), [:])
        XCTAssertThrowsError(try CityLiveFeed.arrivals(Data(#"{"error":"spent"}"#.utf8)))
    }
    func testWhatIsAsked() {
        let url = CityLiveQuestion.stop(city: "txg", name: "臺中車站(A+B月台)").url(base: "https://x.supabase.co")
        XCTAssertEqual(url?.absoluteString.hasPrefix("https://x.supabase.co/functions/v1/live?city=txg&stop=%E8%87%BA"), true)
        XCTAssertEqual(url?.absoluteString.contains("A%2BB"), true)
        XCTAssertEqual(CityLiveQuestion.railway.url(base: "https://x")?.absoluteString, "https://x/functions/v1/live?rail=tra")
        XCTAssertEqual(CityLiveQuestion.city(of: "thbx"), "thb"); XCTAssertNil(CityLiveQuestion.city(of: "ntpc"))
    }
    func testDelaysAreKnownByTheTrainsNumber() throws {
        let said = Int(now.timeIntervalSince1970)
        let (at, delays) = try CityLiveFeed.delays(answer(#"["0123","1000",2,7,\#(said)],["45","1000",2,0,\#(said - 3_600)],["46","1000",1,0,0]"#))
        XCTAssertEqual(delays.mapValues(\.minutes), ["123": 7, "46": 0])
        XCTAssertEqual(at, now)
        func train(_ line: String) -> ScheduledTrain {
            ScheduledTrain(id: line + ":123@2026-12-29", lineID: line, kind: .local, number: "123", via: 0, direction: "", basis: .timetable, midnight: now, stops: [])
        }
        let first = CityLiveFeed.news(delays, trains: [train("rail:TRA"), train("rail:THSR")], after: [:], fetchedAt: at, at: now)
        XCTAssertEqual(first.keys.sorted(), ["rail:TRA:123@2026-12-29"]); XCTAssertEqual(first.values.first?.lag.value(at: now), 420)
        let later = CityLiveFeed.news(["123": RailDelay(minutes: 9, observedAt: now)], trains: [train("rail:TRA")], after: first, fetchedAt: at, at: now)
        XCTAssertEqual(later.values.first?.lag.value(at: now), 420, "It is caught up with, not jumped to"); XCTAssertEqual(later.values.first?.lag.to, 540)
    }

    func testAPhoneAsksLessWhereAskingDoesNotHelp() {
        var patience = RelayPatience(); let now = Date(timeIntervalSince1970: 1_800_000_000)
        func rest() -> Double { Double((0...4_000).first { patience.mayAsk(at: now.addingTimeInterval(Double($0))) } ?? -1) }
        XCTAssertEqual(rest(), 0)
        // One failure is nothing; the third in a row is a minute's rest, and it grows to a quarter of an hour.
        patience.heard(.trouble, at: now); patience.heard(.trouble, at: now); XCTAssertEqual(rest(), 0)
        patience.heard(.trouble, at: now); XCTAssertEqual(rest(), 60)
        for _ in 0..<6 { patience.heard(.trouble, at: now) }; XCTAssertEqual(rest(), 900)
        patience = RelayPatience(); patience.heard(.trouble, at: now); patience.heard(.trouble, at: now); patience.heard(.answer, at: now)
        patience.heard(.trouble, at: now); XCTAssertEqual(rest(), 0, "A good answer wipes the slate")
        patience.heard(.spent, at: now); XCTAssertEqual(rest(), 30)
        for _ in 0..<8 { patience.heard(.spent, at: now) }; XCTAssertEqual(rest(), 900)
        patience.heard(.absent, at: now); XCTAssertEqual(rest(), 1_800)
    }
}

import XCTest
@testable import TransitCore

final class TaxiTests: XCTestCase {
    private func at(_ time: String) -> Date { ISO8601DateFormatter().date(from: time + ":00+08:00")! }
    private let taipei101 = Coordinate(latitude: 25.0340, longitude: 121.5645)

    func testCountiesAreFoundWhereTheyAre() throws {
        let map = try XCTUnwrap(CountyMap.shared)
        for (latitude, longitude, county) in [(25.0340, 121.5645, "臺北市"), (25.0143, 121.4637, "新北市"), (25.1319, 121.7394, "基隆市"), (24.9890, 121.3136, "桃園市"),
                                              (24.8016, 120.9716, "新竹市"), (24.8084, 121.0402, "新竹縣"), (24.1369, 120.6850, "臺中市"), (24.0810, 120.5385, "彰化縣"),
                                              (23.8650, 120.9116, "南投縣"), (23.4791, 120.4411, "嘉義市"), (22.9971, 120.2126, "臺南市"), (22.6394, 120.3020, "高雄市"),
                                              (22.6690, 120.4860, "屏東縣"), (24.7546, 121.7580, "宜蘭縣"), (23.9927, 121.6010, "花蓮縣"), (22.7937, 121.1232, "臺東縣")] {
            XCTAssertEqual(map.county(at: Coordinate(latitude: latitude, longitude: longitude)), county)
        }
        XCTAssertNil(map.county(at: Coordinate(latitude: 24.0, longitude: 119.99)))
        XCTAssertNil(map.county(at: Coordinate(latitude: 35.68, longitude: 139.76)))
        XCTAssertNil(map.county(at: Coordinate(latitude: .nan, longitude: 121)))
    }
    func testTheMeterCountsRoadTimeAndNight() throws {
        let day = at("2026-12-29T14:00"), night = at("2026-12-29T23:30")
        let taipei = try XCTUnwrap(TaxiMeter.at(taipei101, date: day))
        XCTAssertEqual(taipei.fare(meters: 1_250, at: day), 85)
        XCTAssertEqual(taipei.fare(meters: 1_251, at: day), 90)
        // 3,750 m beyond the start are 19 steps.
        XCTAssertEqual(taipei.fare(meters: 5_000, at: day), 180)
        XCTAssertEqual(taipei.fare(meters: 5_000, at: night), 200)
        XCTAssertEqual(taipei.fare(meters: 5_000, at: at("2026-12-30T05:59")), 200); XCTAssertEqual(taipei.fare(meters: 5_000, at: at("2026-12-30T06:00")), 180)
        // Eighteen minutes for those five kilometres: about six of them standing still.
        XCTAssertEqual(taipei.fare(meters: 5_000, seconds: 1_080, at: day), 210)
        // A clear motorway costs nothing for time.
        XCTAssertEqual(taipei.fare(meters: 20_000, seconds: 900, at: day), taipei.fare(meters: 20_000, at: day))
        XCTAssertEqual(taipei.fare(meters: .nan, seconds: .infinity, at: day), 85)
        // Kaohsiung's night has shorter steps rather than a surcharge.
        let kaohsiung = try XCTUnwrap(TaxiMeter.of("高雄市", date: night))
        XCTAssertEqual(kaohsiung.fare(meters: 5_000, at: day), 180); XCTAssertEqual(kaohsiung.fare(meters: 5_000, at: night), 205)
    }
    func testAnnouncedFaresBeginOnTheirDay() throws {
        func start(_ time: String) throws -> Int { let date = at(time); return try XCTUnwrap(TaxiMeter.of("新北市", date: date)).fare(meters: 0, at: date) }
        XCTAssertEqual(try start("2027-01-31T12:00"), 85); XCTAssertEqual(try start("2027-02-01T12:00"), 135); XCTAssertEqual(try start("2027-02-10T23:30"), 155)
        XCTAssertEqual(try start("2027-02-11T12:00"), 85); XCTAssertEqual(try start("2027-03-31T23:59"), 105)
        XCTAssertEqual(try start("2027-04-01T00:00"), 130); XCTAssertEqual(try start("2027-04-01T12:00"), 100)
    }
    /// Ten kilometres by day and by night, as the counties' own tables work them out.
    func testEveryCountyOfTheIslandHasItsMeter() throws {
        let day = at("2027-01-05T14:00"), night = at("2027-01-05T23:30"), evening = at("2027-01-05T22:30")
        for (county, byDay, byNight) in [("臺北市", 305, 325), ("桃園市", 310, 310), ("新竹縣", 320, 340), ("新竹市", 320, 340), ("苗栗縣", 320, 340), ("臺中市", 305, 325), ("彰化縣", 305, 325),
                                         ("南投縣", 305, 325), ("雲林縣", 320, 340), ("嘉義市", 300, 320), ("嘉義縣", 300, 320), ("臺南市", 305, 355), ("高雄市", 305, 355),
                                         ("屏東縣", 325, 375), ("宜蘭縣", 290, 340), ("花蓮縣", 320, 360), ("臺東縣", 320, 360)] {
            let meter = try XCTUnwrap(TaxiMeter.of(county, date: day), county)
            XCTAssertEqual(meter.fare(meters: 10_000, at: day), byDay, county); XCTAssertEqual(meter.fare(meters: 10_000, at: night), byNight, county)
        }
        // Where the night begins at ten.
        XCTAssertEqual(try ["雲林縣", "嘉義縣", "臺東縣", "宜蘭縣"].map { try XCTUnwrap(TaxiMeter.of($0, date: day)).fare(meters: 0, at: evening) }, [120, 120, 120, 120])
        XCTAssertEqual(try XCTUnwrap(TaxiMeter.of("屏東縣", date: day)).fare(meters: 1_000, at: evening), 100)
        // Hualien's start rose with the new year.
        XCTAssertEqual(try ["2026-12-31T14:00", "2027-01-01T14:00"].map { try XCTUnwrap(TaxiMeter.of("花蓮縣", date: at($0))).fare(meters: 500, at: day) }, [100, 120])
    }
    /// A county whose rate was not found is weighed like the others, and its price is not shown.
    func testAnUnknownRateIsNotShownAsAPrice() {
        let yilan = Coordinate(latitude: 24.7546, longitude: 121.7580), jiaoxi = Coordinate(latitude: 24.8270, longitude: 121.7750), date = at("2026-12-29T14:00")
        // Penghu: in no county of the map.
        let ride = TaxiRide.fare(from: Coordinate(latitude: 23.5654, longitude: 119.5800), to: Coordinate(latitude: 23.5687, longitude: 119.6280), at: date)
        XCTAssertFalse(ride.published); XCTAssertGreaterThan(ride.amount, 100)
        XCTAssertTrue(TaxiRide.fare(from: taipei101, to: Coordinate(latitude: 25.06, longitude: 121.52), at: date).published)
        XCTAssertTrue(TaxiRide.offered(from: yilan, to: jiaoxi)); XCTAssertFalse(TaxiRide.offered(from: yilan, to: yilan))
        XCTAssertFalse(TaxiRide.offered(from: taipei101, to: Coordinate(latitude: 22.6394, longitude: 120.3020)))
    }

    private func ride(_ id: String, _ mode: TransportMode, _ from: Coordinate, _ to: Coordinate, interval: Int) -> TransitRide {
        var route = BusRoute(id: id, parentID: id, name: id, variantName: "", departure: "A", destination: "B")
        route.mode = mode
        let stops = [from, to].enumerated().map { BusStop(id: "\(id)-\($0.offset)", routeID: id, stationID: "\(id)-\($0.offset)", name: "\($0.offset)", direction: "0", sequence: $0.offset, coordinate: $0.element) }
        var ride = TransitRide(route: route, direction: "0", stops: stops, coordinates: [from, to])
        ride.railService = BusDayService(window: BusServiceWindow(first: "0500", last: "2359"), headway: BusHeadway(lowerSeconds: Double(interval * 60), upperSeconds: Double(interval * 60)))
        return ride
    }
    private var home: Coordinate { Coordinate(latitude: 24.9500, longitude: 121.5400) }
    private var station: Coordinate { Coordinate(latitude: 24.9800, longitude: 121.5420) }
    private var town: Coordinate { Coordinate(latitude: 25.0500, longitude: 121.5450) }
    /// A bus that takes `bus` minutes down to the metro, and the metro into town.
    private func trip(bus: Double, every interval: Int = 20) -> TransitTrip {
        TransitTrip(rides: [ride("bus", .bus, home, station, interval: interval), ride("metro", .metro, station, town, interval: 5)], accessDistance: 200, egressDistance: 150,
                    transferDistance: 80, score: 0, rideSeconds: [bus * 60, 900], transferDistances: [80], transferSeconds: [-1])
    }
    func testATaxiToTheMetroIsOfferedWhenItSavesEnough() throws {
        let day = at("2026-12-29T14:00")
        let found = TaxiConnections.trips(from: [trip(bus: 30)], origin: home, destination: town, at: day)
        XCTAssertEqual(found.count, 1)
        let taxi = try XCTUnwrap(found.first)
        XCTAssertEqual(taxi.rides.map(\.route.id), ["metro"]); XCTAssertEqual(taxi.drives, [0]); XCTAssertEqual(taxi.rideSeconds, [900])
        XCTAssertEqual(taxi.accessDistance, home.distance(to: station), accuracy: 1); XCTAssertEqual(taxi.egressDistance, 150)
        XCTAssertTrue(taxi.transferDistances.isEmpty); XCTAssertNotEqual(taxi.id, trip(bus: 30).id)
        XCTAssertEqual(taxi.planningWalkSeconds.count, 2)
        // A bus nearly as quick needs no taxi, and a trip that already begins with one is left alone.
        XCTAssertTrue(TaxiConnections.trips(from: [trip(bus: 8, every: 6)], origin: home, destination: town, at: day).isEmpty)
        XCTAssertTrue(TaxiConnections.trips(from: found, origin: home, destination: town, at: day).isEmpty)
        XCTAssertTrue(TaxiConnections.trips(from: [], origin: home, destination: town, at: day).isEmpty)
    }
    func testATaxiFromTheMetroKeepsTheRidesBeforeIt() throws {
        let back = TransitTrip(rides: [ride("metro", .metro, town, station, interval: 5), ride("bus", .bus, station, home, interval: 20)], accessDistance: 150, egressDistance: 200,
                               transferDistance: 80, score: 0, rideSeconds: [900, 1_800], transferDistances: [80], transferSeconds: [-1])
        let taxi = try XCTUnwrap(TaxiConnections.trips(from: [back], origin: town, destination: home, at: at("2026-12-29T14:00")).first)
        XCTAssertEqual(taxi.rides.map(\.route.id), ["metro"]); XCTAssertEqual(taxi.drives, [1]); XCTAssertEqual(taxi.accessDistance, 150)
        XCTAssertEqual(taxi.egressDistance, station.distance(to: home), accuracy: 1)
    }

    private func choice(_ id: String, _ minutes: Double, walking: Double = 5, transfers: Int = 1, taxi: Int? = nil, group: String? = nil, idle: Double = 0) -> JourneyChoice {
        JourneyChoice(id: id, group: group ?? id, elapsed: minutes * 60, walking: walking * 60, waiting: 0, transfers: transfers, rentals: 0, unknownWaits: 0,
                      expense: taxi.map(TaxiRide.expense) ?? 0, drives: taxi != nil, hailed: taxi != nil, idle: idle * 60)
    }
    /// The taxi wins on time, walking and transfers nearly everywhere; the riders of this app still came for transit.
    func testATaxiNeverPushesTransitOut() {
        let transit = [choice("metro", 34), choice("bus", 45, transfers: 0), choice("walkless", 47, walking: 2, transfers: 2)]
        let alone = JourneyChoiceRanking.recommended(transit)
        XCTAssertEqual(alone.count, 3)
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("taxi", 18, walking: 0, transfers: 0, taxi: 215, group: "taxi")] + transit), alone + ["taxi"])
        // To the metro by taxi: third when it saves ten minutes, otherwise at the end.
        XCTAssertEqual(JourneyChoiceRanking.recommended(transit + [choice("part", 22, taxi: 120), choice("taxi", 18, transfers: 0, taxi: 215, group: "taxi")]),
                       Array(alone.prefix(2)) + ["part", alone[2], "taxi"])
        XCTAssertEqual(JourneyChoiceRanking.recommended(transit + [choice("part", 28, taxi: 120)]), alone + ["part"])
    }
    func testATaxiLeadsWhereTransitHardlyGoes() {
        let taxi = choice("taxi", 20, walking: 0, transfers: 0, taxi: 235, group: "taxi")
        XCTAssertEqual(JourneyChoiceRanking.recommended([taxi]), ["taxi"])
        // At one in the morning the first metro is five hours away.
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("first metro", 330, idle: 295), taxi]).first, "taxi")
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("two buses", 110, walking: 20, transfers: 2), taxi]).first, "taxi")
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("bus", 60), taxi]).first, "bus")
        // A long and dear ride does not lead for an hour saved.
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("train", 105), choice("taxi", 40, transfers: 0, taxi: 1_100, group: "taxi")]).first, "train")
    }
    func testWhatATaxiGainsAndCosts() {
        let metro = choice("metro", 40), part = choice("part", 25, taxi: 120), whole = choice("taxi", 18, taxi: 215, group: "taxi")
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for: part, versus: metro), "快 15 分，要搭計程車")
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for: whole, versus: metro), "快 22 分")
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for: metro, versus: whole), "不用搭計程車，慢 22 分")
    }
    func testDrivingIsNotCountedAsWalking() {
        var duration = JourneyDuration(riding: [], walking: [1_380], arrivals: [], at: at("2026-12-29T14:00"))
        duration.drivingSeconds = 1_080; duration.hailingSeconds = 300
        XCTAssertEqual(duration.onFootSeconds, 0)
        XCTAssertEqual(duration.components.map(\.kind), [.hailing, .driving])
        XCTAssertEqual(duration.components.map(\.seconds).reduce(0, +), duration.totalSeconds)
        XCTAssertEqual(duration.waitingLabel, "已含等計程車約 5 分")
    }
    func testUberIsGivenBothEnds() throws {
        let town = Coordinate(latitude: 25.05, longitude: 121.545)
        let here = try XCTUnwrap(UberLink.ride(from: nil, to: town, name: "A&B 咖啡+茶", address: "臺北市 1 號"))
        XCTAssertEqual(here.scheme, "uber"); XCTAssertEqual(UberLink.store.path, "/tw/app/id368677368")
        let items = try XCTUnwrap(URLComponents(url: here, resolvingAgainstBaseURL: false)?.queryItems)
        let values = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(values["action"], "setPickup"); XCTAssertEqual(values["pickup"], "my_location")
        XCTAssertEqual(values["dropoff[latitude]"], "25.050000"); XCTAssertEqual(values["dropoff[longitude]"], "121.545000")
        XCTAssertEqual(values["dropoff[nickname]"], "A&B 咖啡+茶"); XCTAssertEqual(values["dropoff[formatted_address]"], "臺北市 1 號")
        XCTAssertTrue(here.absoluteString.contains("%2B")); XCTAssertFalse(here.absoluteString.contains("["))
        let there = try XCTUnwrap(UberLink.ride(from: home, to: town, name: ""))
        XCTAssertTrue(there.absoluteString.contains("24.950000")); XCTAssertFalse(there.absoluteString.contains("my_location"))
        XCTAssertFalse(there.absoluteString.contains("formatted_address"))
    }

    // MARK: On the way

    /// Four kilometres east along one road, driven at 10 m/s.
    private var road: [Coordinate] { (0...40).map { Coordinate(latitude: 25.04, longitude: 121.50 + Double($0) * 0.001) } }
    private func drive(_ progress: inout DrivingProgress, seconds: Range<Int>, latitude: Double = 25.04, from start: Date) {
        for second in stride(from: seconds.lowerBound, to: seconds.upperBound, by: 5) {
            let now = start.addingTimeInterval(Double(second))
            progress.update(coordinate: Coordinate(latitude: latitude, longitude: 121.50 + Double(second) * 0.0001), accuracy: 15, timestamp: now, now: now)
        }
    }
    func testADriveCountsDownAndKnowsItIsUnderWay() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var progress = DrivingProgress(coordinates: road, distance: 4_000, seconds: 400)
        progress.update(coordinate: road[0], accuracy: 20, timestamp: start, now: start)
        XCTAssertFalse(progress.travelling); XCTAssertEqual(progress.remainingSeconds, 400, accuracy: 5)
        drive(&progress, seconds: 5..<205, from: start)
        XCTAssertTrue(progress.travelling)
        XCTAssertEqual(progress.remainingDistance, 2_000, accuracy: 60); XCTAssertEqual(progress.remainingSeconds, 200, accuracy: 8)
        XCTAssertFalse(progress.arriving); XCTAssertLessThan(progress.remainingCoordinates.count, road.count)
        drive(&progress, seconds: 205..<396, from: start)
        XCTAssertTrue(progress.arriving)
    }
    func testWalkingToTheKerbIsNotADrive() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var progress = DrivingProgress(coordinates: road, distance: 4_000, seconds: 400)
        for second in stride(from: 0, to: 300, by: 5) {
            let now = start.addingTimeInterval(Double(second))
            progress.update(coordinate: Coordinate(latitude: 25.04, longitude: 121.50 + Double(second) * 0.000015), accuracy: 15, timestamp: now, now: now)
        }
        XCTAssertFalse(progress.travelling)
    }
    func testADriverWhoTakesAnotherRoadGetsANewOne() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var progress = DrivingProgress(coordinates: road, distance: 4_000, seconds: 400)
        drive(&progress, seconds: 0..<100, from: start)
        XCTAssertFalse(progress.needsReroute(at: start.addingTimeInterval(95)))
        drive(&progress, seconds: 100..<140, latitude: 25.0445, from: start)
        XCTAssertTrue(progress.needsReroute(at: start.addingTimeInterval(135)))
        // Reckoned from here meanwhile, and told again once back on the road.
        XCTAssertGreaterThan(progress.remainingDistance, 2_600)
        drive(&progress, seconds: 140..<160, from: start)
        XCTAssertFalse(progress.needsReroute(at: start.addingTimeInterval(160)))
        XCTAssertEqual(progress.remainingDistance, 2_450, accuracy: 80)
    }
    func testUberIsSentToTheExitByName() throws {
        let link = try XCTUnwrap(UberLink.ride(from: Coordinate(latitude: 25.0411, longitude: 121.5654), pickup: "捷運市政府站 2 號出口",
                                               to: Coordinate(latitude: 25.03, longitude: 121.58), name: "家"))
        let items = try XCTUnwrap(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.first { $0.name == "pickup[nickname]" }?.value, "捷運市政府站 2 號出口")
        XCTAssertNil(items.first { $0.name == "pickup" })
    }
}

final class TaiwanTaxiTests: XCTestCase {
    func testAnAddressIsWhatOneSaysOnThePhone() {
        XCTAssertEqual(TaiwanTaxi.spoken("110台灣台北市信義區信義路五段7號"), "台北市信義區信義路五段7號")
        XCTAssertEqual(TaiwanTaxi.spoken("臺灣 11008 臺北市信義區市府路1號"), "臺北市信義區市府路1號")
        XCTAssertEqual(TaiwanTaxi.spoken("台灣大道三段99號"), "台灣大道三段99號", "Taichung's boulevard is no country")
        XCTAssertEqual(TaiwanTaxi.spoken("No. 7, Section 5, Xinyi Road"), "", "Nobody reads that out to the operator")
    }
    func testPartsOfAPlaceMakeOneAddress() {
        XCTAssertEqual(TaiwanTaxi.spoken(city: "台北市", district: "信義區", street: "市府路", number: "1"), "台北市信義區市府路1號")
        XCTAssertEqual(TaiwanTaxi.spoken(city: "台北市", district: "台北市", street: "市府路", number: "1號"), "台北市市府路1號")
        XCTAssertEqual(TaiwanTaxi.spoken(city: "台北市", district: "信義區", street: "台北市信義區市府路", number: nil), "台北市信義區市府路")
        XCTAssertEqual(TaiwanTaxi.spoken(city: "台北市", district: "信義區", street: nil, number: "1"), "")
    }
}

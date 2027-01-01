import XCTest
@testable import TransitCore

final class TripRankingTests: XCTestCase {
    /// A bus trip of the given routes, each with its departures in minutes of the day.
    private func buses(_ id: String, _ lines: [(name: String, departures: [Int], seconds: Double)]) -> TransitTrip {
        let rides = lines.enumerated().map { index, line -> TransitRide in
            let a = Coordinate(latitude: 25.02 + Double(index) * 0.02, longitude: 121.54), b = Coordinate(latitude: 25.04 + Double(index) * 0.02, longitude: 121.54)
            var route = BusRoute(id: line.name, parentID: line.name, name: line.name, variantName: "", departure: "起點", destination: "終點")
            let service = BusDayService(window: nil, headway: nil, departures: line.departures)
            route.servicePlans = ["0": BusServicePlan(weekday: service, holiday: service)]
            let stops = [BusStop(id: line.name + "a", routeID: line.name, stationID: line.name + "a", name: "起點", direction: "0", sequence: 1, coordinate: a),
                         BusStop(id: line.name + "b", routeID: line.name, stationID: line.name + "b", name: "終點", direction: "0", sequence: 2, coordinate: b)]
            return TransitRide(route: route, direction: "0", stops: stops, coordinates: [a, b])
        }
        return TransitTrip(rides: rides, accessDistance: 100, egressDistance: 100, transferDistance: 0, score: 0, rideSeconds: lines.map(\.seconds)).asVariant(id)
    }
    private let night = ISO8601DateFormatter().date(from: "2026-12-25T00:42:00+08:00")!
    private func timing(_ trip: TransitTrip, _ date: Date) -> JourneyDuration {
        JourneyDuration(assessment: TripRanking.assessment(trip, estimates: .init(), at: date), riding: trip.rideSeconds)
    }
    func testNobodyWaitsForTheMorningBusAtAStopOnTheWay() throws {
        // The night bus at 00:55, then hours at a stop until the day route starts at 05:30.
        let stranding = buses("night", [("212夜", [55, 95], 1_200), ("284", [330, 345, 360], 900)])
        let morning = buses("morning", [("藍幹線", [350, 360, 370], 1_800)])
        XCTAssertGreaterThan(timing(stranding, night).strandedSeconds, 3 * 3_600)
        XCTAssertLessThan(timing(stranding, night).totalSeconds, timing(morning, night).totalSeconds, "It does arrive a little earlier")
        XCTAssertEqual(TripRanking.recommended([stranding, morning], estimates: .init(), at: night, limit: 3).map(\.id), [morning.id])
        XCTAssertEqual(TripRanking.stranding([stranding, morning].map { ($0.id, timing($0, night)) }), [stranding.id])
        XCTAssertEqual(TripRanking.recommended([stranding], estimates: .init(), at: night, limit: 3).map(\.id), [stranding.id], "Better than no way at all")
    }
    func testAFirstBusHoursAwayIsWaitedForAtHome() throws {
        let trip = buses("morning", [("藍幹線", [350, 360, 370], 1_800)]), value = timing(trip, night)
        XCTAssertGreaterThan(value.totalSeconds, 5 * 3_600)
        XCTAssertLessThan(value.tripSeconds, 45 * 60)
        let leave = try XCTUnwrap(value.leaveBy(trip.rides))
        XCTAssertEqual(night.addingTimeInterval(value.totalSeconds).timeIntervalSince(leave), value.tripSeconds, accuracy: 1)
        XCTAssertEqual(value.components.reduce(0) { $0 + $1.seconds }, value.tripSeconds, accuracy: 1)
        // By day the wait for the next bus is part of the trip, as before.
        let day = night.addingTimeInterval(5 * 3_600), usual = timing(trip, day)
        XCTAssertEqual(usual.idleSeconds, 0); XCTAssertNil(usual.leaveBy(trip.rides)); XCTAssertEqual(usual.tripSeconds, usual.totalSeconds)
    }
    func testATripWithAGapBeforeMorningSetsOutLaterWhenThatArrivesAsEarly() {
        let trip = buses("both", [("307", Array(stride(from: 50, through: 400, by: 10)), 900), ("284", [330, 345, 360], 900)]), value = timing(trip, night)
        XCTAssertEqual(value.strandedSeconds, 0)
        XCTAssertLessThan(value.tripSeconds, 75 * 60)
        XCTAssertLessThan(value.totalSeconds, 5.5 * 3_600)
    }
    func testWhoSetsOutLaterDoesNotStandHalfAnHourAtTheFirstStop() {
        // The only bus from the change on leaves at 16:25; the one that meets it at 15:40, hours after the one of 09:20.
        let trip = buses("village", [("5619", [560, 940], 1_800), ("0551", [985], 420)]), morning = night.addingTimeInterval(7.55 * 3_600)
        let value = TripRanking.assessment(trip, estimates: .init(), at: morning)
        XCTAssertGreaterThan(value.heldSeconds, 6 * 3_600, "The rest of the day is the rider's own")
        XCTAssertLessThan(value.waits[0].seconds, 15 * 60); XCTAssertLessThan(value.waits[1].seconds, 30 * 60)
        XCTAssertEqual(value.elapsedSeconds, 985 * 60 - BusServiceWindow.secondsOfDay(at: morning) + 420 + (trip.planningWalkSeconds.last ?? 0), accuracy: 60, "Arriving no later for it")
    }
    func testTheMorningIsNotOfferedWhileATripTonightGetsThere() {
        let tonight = buses("tonight", [("212夜", [55, 95], 1_800)]), morning = buses("morning", [("藍幹線", [350, 360, 370], 900)])
        XCTAssertEqual(TripRanking.recommended([morning, tonight], estimates: .init(), at: night, limit: 3).map(\.id), [tonight.id])
        // On foot all night is not a reason to leave the morning out.
        let walk = JourneyDuration(riding: [], walking: [9_000], arrivals: [], at: night)
        XCTAssertEqual(TripRanking.stranding([("walk", walk), (morning.id, timing(morning, night))]), [])
        XCTAssertEqual(TripRanking.stranding([(tonight.id, timing(tonight, night)), (morning.id, timing(morning, night))]), [morning.id])
    }
    func testNobodyGoesOutAtNightForABusOfUnknownHours() {
        let unknown = buses("unknown", [("預約車", [], 900)])
        var route = BusRoute(id: "內湖幹線", parentID: "內湖幹線", name: "內湖幹線", variantName: "", departure: "起點", destination: "終點")
        let hours = BusDayService(window: BusServiceWindow(first: "0450", last: "2330"), headway: BusHeadway(published: "0510"))
        route.servicePlans = ["0": BusServicePlan(weekday: hours, holiday: hours)]; route.serviceWindows = ["0": [hours.window!]]
        let template = buses("morning", [("x", [], 1_800)])
        let morning = template.replacingRides([TransitRide(route: route, direction: "0", stops: template.rides[0].stops, coordinates: [])])
        XCTAssertEqual(TripRanking.recommended([unknown, morning], estimates: .init(), at: night, limit: 3).map(\.id), [morning.id])
        let day = night.addingTimeInterval(9 * 3_600)
        XCTAssertEqual(TripRanking.recommended([unknown, morning], estimates: .init(), at: day, limit: 3, diverse: false).count, 2)
    }
    func testByDayABusOfUnknownHoursBeatsTheOneOfTomorrow() {
        let day = night.addingTimeInterval(9 * 3_600)
        let unknown = buses("unknown", [("社區巴士", [], 900)]), tomorrow = buses("tomorrow", [("791", [500], 900)])
        XCTAssertEqual(TripRanking.recommended([tomorrow, unknown], estimates: .init(), at: day, limit: 3).map(\.id), [unknown.id])
    }
    func testALateFirstRideDoesNotAddItsDelayToAFrequentConnection() {
        let hours = BusServiceWindow(first: "0500", last: "2330")
        var first = BusDayService(window: hours, headway: BusHeadway(published: "1040"))
        let frequent = BusDayService(window: hours, headway: BusHeadway(published: "0404"))
        let value = TripRanking.assess(riding: [1_800, 600], walking: [0, 0, 0], arrivals: [nil, nil], services: [first, frequent], at: night.addingTimeInterval(9 * 3_600))
        XCTAssertGreaterThan(value.upperSeconds - value.lowerSeconds, 1_200, "The first one may come late")
        XCTAssertLessThan(value.waits[1].seconds, 300, "The next bus is waited for just as long whenever the rider gets there")
        // A bus that runs once a day is what the trip is for: it is not put off to tomorrow because the first may be late.
        first.headway = BusHeadway(published: "2040")
        let once = TripRanking.assess(riding: [1_800, 600], walking: [0, 0, 0], arrivals: [nil, nil], services: [first, BusDayService(departures: [645])], at: night.addingTimeInterval(9 * 3_600))
        XCTAssertLessThan(once.elapsedSeconds, 2 * 3_600)
    }
    func testTonightsLastBusSaysNothingAboutTheMorning() {
        let services = [BusDayService(departures: [360, 370]), BusDayService(departures: [370, 385, 400])]
        let value = TripRanking.assess(riding: [600, 600], walking: [300, 60, 60], arrivals: [nil, -3], services: services, at: night)
        XCTAssertFalse(value.unavailable); XCTAssertEqual(value.waits.last?.evidence, .timetable)
        XCTAssertTrue(TripRanking.assess(riding: [600, 600], walking: [300, 60, 60], arrivals: [nil, -3],
            services: [BusDayService(departures: [55, 65]), services[1]], at: night).unavailable)
    }
    /// At ten in the morning a card said 「捷運與公車已收班」 because the village's next bus came at a quarter past eleven.
    func testALongWaitByDayIsNotANight() throws {
        let trip = buses("village", [("綠2-1", [675, 1_290], 600)])
        func timing(_ minutes: Double) -> JourneyDuration {
            let date = night.addingTimeInterval(minutes * 60 - BusServiceWindow.secondsOfDay(at: night))
            return JourneyDuration(assessment: TripRanking.assessment(trip, estimates: .init(), at: date), riding: trip.rideSeconds)
        }
        for minutes in [590.0, 600, 700, 900] { XCTAssertGreaterThan(timing(minutes).morningSeconds, 0, "\(minutes)"); XCTAssertFalse(timing(minutes).overnight, "\(minutes)") }
        for minutes in [1_300.0, 1_430, 60, 250] { XCTAssertTrue(timing(minutes).overnight, "\(minutes)") }
        XCTAssertFalse(timing(660).overnight)
        XCTAssertTrue(timing(600).waitsAtHome(0)); XCTAssertFalse(timing(660).waitsAtHome(0), "A quarter of an hour is waited for at the stop")
    }
    func testTheFirstBusOfTheMorningIsOfferedAfterTonightsLast() throws {
        var trip = buses("morning", [("藍幹線", [350, 360, 370], 1_800), ("284", [330, 345, 360, 375, 390, 405], 600)])
        let gone = EstimateFeed(seconds: ["藍幹線:藍幹線a": -3, "284:284a": -3], updatedAt: night)
        XCTAssertTrue(TripRanking.assessment(trip, estimates: gone, at: night).unavailable, "Tonight it runs no more")
        trip.forTheMorning = true
        let value = TripRanking.assessment(trip, estimates: gone, at: night), timing = JourneyDuration(assessment: value, riding: trip.rideSeconds)
        XCTAssertFalse(value.unavailable); XCTAssertGreaterThan(timing.morningSeconds, 4 * 3_600); XCTAssertEqual(timing.strandedSeconds, 0)
        XCTAssertLessThan(timing.tripSeconds, 75 * 60); XCTAssertTrue(timing.overnight)
        let leave = try XCTUnwrap(timing.leaveBy(trip.rides)), clock = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "Asia/Taipei")!, from: leave)
        XCTAssertEqual(clock.hour, 5); XCTAssertTrue((40...50).contains(clock.minute!), "\(clock)")
        // A first bus of five at a metro that opens at six: a later one of them meets it just as well.
        var early = buses("early", [("紅53", Array(stride(from: 300, through: 400, by: 10)), 900), ("284", [390, 400, 410], 600)]); early.forTheMorning = true
        let first = JourneyDuration(assessment: TripRanking.assessment(early, estimates: EstimateFeed(seconds: ["紅53:紅53a": -3, "284:284a": -3], updatedAt: night), at: night), riding: early.rideSeconds)
        XCTAssertEqual(first.strandedSeconds, 0); XCTAssertLessThan(first.waits[1].seconds, 25 * 60); XCTAssertLessThan(first.tripSeconds, 70 * 60)
        XCTAssertLessThanOrEqual(night.addingTimeInterval(first.totalSeconds).timeIntervalSince(night), Double(410 - 42) * 60 + 1_200)
        // The same answer without any news from the road, and none in the afternoon.
        XCTAssertEqual(TripRanking.assessment(trip, estimates: .init(), at: night).elapsedSeconds, value.elapsedSeconds, accuracy: 900)
        let day = night.addingTimeInterval(15 * 3_600)
        XCTAssertTrue(TripRanking.assessment(trip, estimates: EstimateFeed(seconds: gone.seconds, updatedAt: day), at: day).unavailable)
        // A bus nobody publishes the hours of is not promised for the morning.
        var unknown = buses("unknown", [("社區巴士", [], 900)]); unknown.forTheMorning = true
        XCTAssertTrue(TripRanking.assessment(unknown, estimates: EstimateFeed(seconds: ["社區巴士:社區巴士a": -3], updatedAt: night), at: night).unavailable)
    }
    func testOneCoachIsListedOnce() {
        func choice(_ id: String, _ trunk: String?, _ minutes: Double, walking: Double = 300, transfers: Int = 1) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: minutes * 60, walking: walking, waiting: 300, transfers: transfers, rentals: 0, unknownWaits: 0, coach: trunk != nil, trunk: trunk)
        }
        let direct = choice("direct", "1822", 145), hop = choice("hop", "1822", 146, walking: 100, transfers: 2), other = choice("other", "9003", 150, walking: 60, transfers: 2)
        XCTAssertEqual(JourneyChoiceRanking.recommended([direct, hop, other]), ["direct", "other"])
        // One that spares a long walk is a choice of its own; buses in the city are left as they were.
        XCTAssertEqual(Set(JourneyChoiceRanking.recommended([choice("walk", "1822", 145, walking: 1_200), hop])), ["walk", "hop"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("a", nil, 145), choice("b", nil, 146, walking: 100, transfers: 2)]).count, 2)
    }
    /// 台中高鐵站→市政府 at nine: the 155 (48 min) stood above the 153 (40 min) for one minute less on foot.
    func testAMinuteLessOnFootDoesNotPutTheSlowerBusFirst() {
        func choice(_ id: String, _ minutes: Double, walk: Double) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: minutes * 60, walking: walk * 60, waiting: 300, transfers: 0, rentals: 0, unknownWaits: 0, lines: id)
        }
        let metro = choice("metro", 35, walk: 13), quick = choice("153", 39.3, walk: 5), slow = choice("155", 47.9, walk: 4)
        XCTAssertEqual(JourneyChoiceRanking.recommended([metro, slow, quick]), ["metro", "153", "155"])
        // A walk really spared keeps its place right behind the recommendation.
        let near = choice("door to door", 46, walk: 1), middle = choice("between", 38, walk: 11)
        XCTAssertEqual(JourneyChoiceRanking.recommended([metro, middle, near]).first { $0 != "metro" }, "door to door")
    }
    func testTheSameLinesAreListedOnceWhicheverStopsTheyAreTakenBetween() {
        func choice(_ id: String, _ lines: String?, _ minutes: Double, walking: Double = 9) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: minutes * 60, walking: walking * 60, waiting: 300, transfers: 1, rentals: 0, unknownWaits: 0, lines: lines)
        }
        // 299 to the orange line, and on by bus from the next station instead: one card, and room for another way.
        let best = choice("忠孝新生", "299|O|松江", 62, walking: 7), next = choice("松江南京", "299|O|松江", 64, walking: 6), other = choice("other", "299|235", 70, walking: 4)
        XCTAssertEqual(JourneyChoiceRanking.recommended([best, next, other]), ["忠孝新生", "other"])
        // Between stops that spare a real walk it is a choice of its own.
        XCTAssertEqual(Set(JourneyChoiceRanking.recommended([best, choice("near", "299|O|松江", 66, walking: 1)])), ["忠孝新生", "near"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("a", nil, 62, walking: 7), choice("b", nil, 64, walking: 6)]).count, 2)
        // Of two that are both behind the best, the better one is listed, whichever is found first.
        XCTAssertEqual(JourneyChoiceRanking.recommended([best, choice("slow", "219|O", 75, walking: 1), choice("quick", "219|O", 66, walking: 1.5)]), ["忠孝新生", "quick"])
    }
    func testOneSeatIsWorthALongerRide() {
        func choice(_ id: String, _ minutes: Double, transfers: Int) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: minutes * 60, walking: 600, waiting: 300, transfers: transfers, rentals: 0, unknownWaits: 0, lines: id)
        }
        // Four rides in 74 minutes, or one bus all the way in 103.
        XCTAssertEqual(Set(JourneyChoiceRanking.recommended([choice("four", 74, transfers: 3), choice("77", 103, transfers: 0)])), ["four", "77"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("two", 74, transfers: 1), choice("77", 130, transfers: 0)]), ["two"])
    }
    func testSmallCyclingSavingDoesNotOutweighAnotherRentalButAClearSavingDoes() {
        let simpler=TripRanking.assess(riding:[900],walking:[1500,0],arrivals:[nil],cyclingSeconds:900,rentalCount:1)
        let smallSaving=TripRanking.assess(riding:[900],walking:[1440,0],arrivals:[nil],cyclingSeconds:900,rentalCount:2)
        let clearSaving=TripRanking.assess(riding:[900],walking:[1200,0],arrivals:[nil],cyclingSeconds:900,rentalCount:2)
        XCTAssertLessThan(smallSaving.elapsedSeconds,simpler.elapsedSeconds)
        XCTAssertGreaterThan(smallSaving.score,simpler.score)
        XCTAssertLessThan(clearSaving.score,simpler.score)
    }
    func testRentalConvenienceNeverAddsFakeMinutesToTheJourney() {
        let one=TripRanking.assess(riding:[600],walking:[900,900],arrivals:[3000],cyclingSeconds:1500,rentalCount:1)
        let two=TripRanking.assess(riding:[600],walking:[900,900],arrivals:[3000],cyclingSeconds:1500,rentalCount:2)
        XCTAssertEqual(one.elapsedSeconds,two.elapsedSeconds)
        XCTAssertEqual(one.lowerSeconds,two.lowerSeconds)
        XCTAssertEqual(one.upperSeconds,two.upperSeconds)
        XCTAssertEqual(two.score-one.score,TripRanking.rentalConvenienceSeconds,accuracy:0.001)
    }
    func testCurrentDepartureCanSwitchRecommendationBetweenWalkingAndCyclingOnTheSameRoute() {
        let a=Coordinate(latitude:25.02,longitude:121.54), b=Coordinate(latitude:25.04,longitude:121.51)
        var route=BusRoute(id:"rail",parentID:"rail",name:"捷運",variantName:"",departure:"上車",destination:"下車")
        route.mode = .metro;route.lineCode="G"
        let stops=[BusStop(id:"rail-a",routeID:"rail",stationID:"rail-a",name:"上車",direction:"0",sequence:1,coordinate:a),
                   BusStop(id:"rail-b",routeID:"rail",stationID:"rail-b",name:"下車",direction:"0",sequence:2,coordinate:b)]
        let ride=TransitRide(route:route,direction:"0",stops:stops,coordinates:[a,b])
        let walking=TransitTrip(rides:[ride],accessDistance:300,egressDistance:0,transferDistance:0,score:0,rideSeconds:[900])
        let bike=walking.asVariant("bike"), now=Date()
        let connections:[String:[Double?]]=[walking.id:[300,0],bike.id:[250,0]]
        func recommend(arrival: Int) -> [TransitTrip] {
            TripRanking.recommended([walking,bike],estimates:EstimateFeed(seconds:["rail:rail-a":arrival],updatedAt:now),
                at:now,limit:2,walkingDurations:connections,diverse:false,
                cyclingDurations:[bike.id:250],rentalCounts:[bike.id:1])
        }
        XCTAssertEqual(recommend(arrival:330).first?.id,bike.id,"Cycling is worthwhile when it catches a departure walking would miss")
        XCTAssertEqual(recommend(arrival:900).first?.id,walking.id,"If both catch the same departure, a short walk avoids an unnecessary rental")
    }
    func testExplicitFewerTransferPreferenceChangesRankingWithoutAddingTravelTime() throws {
        let baseline = LiveSettings.Planning()
        var personal = baseline; personal.personalTransferPenaltySeconds = 900
        let direct = TripRanking.assess(riding:[1800],walking:[0,0],arrivals:[0],preferences:baseline)
        let transfer = TripRanking.assess(riding:[500,500],walking:[0,0,0],arrivals:[0,900],preferences:baseline)
        let preferred = TripRanking.assess(riding:[500,500],walking:[0,0,0],arrivals:[0,900],preferences:personal)
        XCTAssertLessThan(transfer.score,direct.score)
        XCTAssertGreaterThan(preferred.score,direct.score)
        XCTAssertEqual(preferred.elapsedSeconds,transfer.elapsedSeconds)
        XCTAssertEqual(baseline.effectiveTransferPenaltySeconds,300)
        let shared = try JSONDecoder().decode(LiveSettings.Planning.self,from:JSONEncoder().encode(personal))
        XCTAssertNil(shared.personalTransferPenaltySeconds)
        XCTAssertEqual(shared.effectiveTransferPenaltySeconds,baseline.effectiveTransferPenaltySeconds)
    }
    func testCyclingConnectorIsNotPenalizedAsFifteenMinutesOfWalking() {
        let a=Coordinate(latitude:25.02,longitude:121.54), b=Coordinate(latitude:25.04,longitude:121.51)
        func trip(_ id: String, seconds: Double) -> TransitTrip {
            let route=BusRoute(id:id,parentID:id,name:id,variantName:"",departure:"起點",destination:"終點")
            let stops=[BusStop(id:id+"a",routeID:id,stationID:id+"a",name:"起點",direction:"0",sequence:1,coordinate:a),
                       BusStop(id:id+"b",routeID:id,stationID:id+"b",name:"終點",direction:"0",sequence:2,coordinate:b)]
            let ride=TransitRide(route:route,direction:"0",stops:stops,coordinates:[a,b])
            return TransitTrip(rides:[ride],accessDistance:0,egressDistance:0,transferDistance:0,score:0,rideSeconds:[seconds])
        }
        let bus=trip("bus",seconds:1400), bikeRail=trip("bike-rail",seconds:600)
        var preference=LiveSettings.Planning();preference.walkingWeight=2.8
        let connectors:[String:[Double?]]=[bus.id:[300,0],bikeRail.id:[900,0]]
        let now=Date()
        let withoutMode=TripRanking.recommended([bus,bikeRail],estimates:.init(),at:now,preferences:preference,walkingDurations:connectors)
        XCTAssertEqual(withoutMode.first?.id,bus.id)
        let accurate=TripRanking.recommended([bus,bikeRail],estimates:.init(),at:now,preferences:preference,
            walkingDurations:connectors,cyclingDurations:[bikeRail.id:700])
        XCTAssertEqual(accurate.first?.id,bikeRail.id,"The connector only has 200 seconds on foot, not 900")
        let timing=TripRanking.assessment(bikeRail,estimates:.init(),at:now,preferences:preference,walkingDurations:connectors[bikeRail.id])
        XCTAssertEqual(timing.elapsedSeconds-timing.waitingSeconds,1500,accuracy:0.001,"All 900 connector seconds still count towards reaching the platform")
        let aligned = bikeRail.asVariant("bike").withEndpointDistances(access:900,egress:300)
        XCTAssertEqual(aligned.rides.map(\.id),bikeRail.rides.map(\.id))
        XCTAssertEqual(aligned.rideSeconds,bikeRail.rideSeconds)
        XCTAssertEqual(aligned.variant,"bike")
        XCTAssertEqual(aligned.accessDistance,900);XCTAssertEqual(aligned.egressDistance,300)
    }
    func testNightServiceDoesNotLookLikeAnEightMinuteWaitInTheAfternoon() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-03T06:00:00Z"))
        XCTAssertEqual(BusServiceWindow.secondsOfDay(at: date), 14 * 3_600)
        let window = try XCTUnwrap(BusServiceWindow(first: "2100", last: "0100"))
        let wait = window.waitBeforeOpening(secondsOfDay: 14 * 3_600, fullRouteSeconds: 3_600)
        XCTAssertEqual(wait, 7 * 3_600)
        let pending = TripRanking.assess(riding: [300], walking: [0, 0], arrivals: [-1], minimumServiceWaits: [wait])
        XCTAssertEqual(pending.waitingSeconds, wait)
        let reportedBus = TripRanking.assess(riding: [300], walking: [0, 0], arrivals: [120], minimumServiceWaits: [wait])
        XCTAssertEqual(reportedBus.waitingSeconds, 120, "A live arriving bus overrides an outdated service window")
    }
    func testOvernightLastBusAndMissingWindowsArePreserved() throws {
        let night = try XCTUnwrap(BusServiceWindow(first: "2100", last: "0100"))
        XCTAssertEqual(night.waitBeforeOpening(secondsOfDay: 30 * 60, fullRouteSeconds: 3_600), 0)
        let daytime = try XCTUnwrap(BusServiceWindow(first: "0530", last: "2330"))
        XCTAssertEqual(daytime.waitBeforeOpening(secondsOfDay: 30 * 60, fullRouteSeconds: 7_200), 0)
        XCTAssertNil(BusServiceWindow(first: "", last: "2330"))
        XCTAssertNil(BusServiceWindow(first: "9900", last: "2330"))
    }
    func testRouteKeypadShortNamesMatchTheOfficialCommuterName() {
        let catalog = RouteCatalog(routes: [
            BusRoute(id: "12", parentID: "12", name: "內科通勤專車12", variantName: "", departure: "甲", destination: "乙"),
            BusRoute(id: "2", parentID: "2", name: "內科通勤專車2", variantName: "", departure: "甲", destination: "乙")
        ])
        XCTAssertEqual(catalog.search("內科2").first?.route.id, "2")
        XCTAssertEqual(catalog.search("內科12").first?.route.id, "12")
        XCTAssertEqual(catalog.search("通勤").count, 2)
    }
    func testNearbyTimesFavorDirectOverAnExtraConnection() {
        let direct = TripRanking.assess(riding: [1_200], walking: [60, 60], arrivals: [300])
        let transfer = TripRanking.assess(riding: [450, 450], walking: [60, 90, 60], arrivals: [180, 960])
        XCTAssertLessThan(transfer.elapsedSeconds, direct.elapsedSeconds)
        XCTAssertLessThan(direct.score, transfer.score, "A small time saving should not outweigh a transfer")
    }
    func testAMuchFasterTransferCanStillBeRecommendedFirst() {
        let direct = TripRanking.assess(riding: [2_400], walking: [60, 60], arrivals: [600])
        let transfer = TripRanking.assess(riding: [450, 450], walking: [60, 90, 60], arrivals: [180, 960])
        XCTAssertLessThan(transfer.score, direct.score)
    }
    func testUnknownDirectArrivalIsNotAutomaticallyWorseThanAKnownTransfer() {
        let direct = TripRanking.assess(riding: [900], walking: [0, 0], arrivals: [nil])
        let transfer = TripRanking.assess(riding: [500, 400], walking: [0, 90, 0], arrivals: [60, nil])
        XCTAssertLessThan(direct.score, transfer.score)
        XCTAssertEqual(direct.uncertainWaits, 1)
    }
    func testAWalkingRouteThatMissesTheFirstBusDoesNotGetAFreeWait() {
        let missed = TripRanking.assess(riding: [600], walking: [420, 60], arrivals: [60])
        let catchable = TripRanking.assess(riding: [600], walking: [60, 60], arrivals: [240])
        XCTAssertTrue(missed.missedFirstArrival)
        XCTAssertGreaterThan(missed.waitingSeconds, 0)
        XCTAssertGreaterThan(missed.score, catchable.score)
        XCTAssertFalse(catchable.missedFirstArrival)
    }
    func testTransferArrivalIsComparedWithWhenThePassengerReachesIt() {
        let missed = TripRanking.assess(riding: [300, 300], walking: [0, 60, 0], arrivals: [60, 120])
        let reachable = TripRanking.assess(riding: [300, 300], walking: [0, 60, 0], arrivals: [60, 600])
        XCTAssertEqual(missed.uncertainWaits, 1)
        XCTAssertEqual(reachable.uncertainWaits, 0)
        XCTAssertEqual(reachable.waitingSeconds, 240)
        XCTAssertGreaterThan(missed.score, reachable.score)
    }
    func testClosedAndNotDepartedAreDifferent() {
        let closed = TripRanking.assess(riding: [300], walking: [0, 0], arrivals: [-4])
        let pending = TripRanking.assess(riding: [300], walking: [0, 0], arrivals: [-1])
        XCTAssertTrue(closed.unavailable)
        XCTAssertTrue(closed.score.isInfinite)
        XCTAssertFalse(pending.unavailable)
        XCTAssertGreaterThan(pending.waitingSeconds, 0)
    }
}

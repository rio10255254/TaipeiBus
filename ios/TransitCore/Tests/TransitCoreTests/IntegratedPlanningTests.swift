import XCTest
@testable import TransitCore

final class IntegratedPlanningTests: XCTestCase {
    private final class Preliminary: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var stages: [[TransitTrip]] = []
        func record(_ trips: [TransitTrip]) { lock.lock(); stages.append(trips); lock.unlock() }
    }
    func testBusesBetweenTheSameStopsAreOneChoiceAndAHopToTheSameBusIsNone() {
        func choice(_ id: String, _ elapsed: Double, walk: Double = 300, transfers: Int = 0, corridor: String, ending: String) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: elapsed, walking: walk, waiting: 120, transfers: transfers, rentals: 0, unknownWaits: 0, corridor: corridor, ending: ending)
        }
        let choices = [choice("300", 1_800, corridor: "a>b", ending: "300:0:b"), choice("302", 2_100, walk: 150, corridor: "a>b", ending: "302:0:b"),
                       choice("37", 1_900, walk: 120, corridor: "c>d", ending: "37:0:d"), choice("12>37", 1_880, walk: 20, transfers: 1, corridor: "e>c|c>d", ending: "37:0:d")]
        XCTAssertEqual(JourneyChoiceRanking.recommended(choices), ["300", "37"])
        // A hop that really is quicker, or that spares a long walk, stays.
        XCTAssertTrue(JourneyChoiceRanking.recommended([choices[2], choice("12>37", 1_500, walk: 20, transfers: 1, corridor: "e>c|c>d", ending: "37:0:d")]).contains("12>37"))
        XCTAssertTrue(JourneyChoiceRanking.recommended([choice("37", 1_900, walk: 900, corridor: "c>d", ending: "37:0:d"), choices[3]]).contains("12>37"))
    }
    /// 10:22 on a Saturday: 311 and 37 to the same metro station, 45 seconds apart, took turns at being recommended three times in half a minute.
    func testTwoWaysAsQuickDoNotTakeTurnsAtBeingRecommended() {
        func choice(_ id: String, _ elapsed: Double, rentals: Int = 0, corridor: String? = "a>b|BR:c>d") -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: elapsed, walking: 720, waiting: 280, transfers: 1, rentals: rentals, unknownWaits: 0, corridor: corridor)
        }
        let shown = choice("311", 2_517), next = choice("37", 2_472)
        XCTAssertEqual(JourneyChoiceRanking.recommended([shown, next]), ["37"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([shown, next], listed: ["311"]), ["311"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([shown, next], listed: ["37"]), ["37"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("311", 2_600), next], listed: ["311"]), ["37"], "Two minutes are worth a change")
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("37", 5_700), shown], listed: ["37"]), ["311"], "And a bus that has gone holds nothing")
        // A bicycle around the five minutes it has to save.
        let plain = choice("plain", 2_500), quick = choice("bike", 2_180, rentals: 1, corridor: nil)
        XCTAssertEqual(JourneyChoiceRanking.recommended([plain, quick]).first, "bike")
        XCTAssertEqual(JourneyChoiceRanking.recommended([plain, quick], listed: ["plain", "bike"]).first, "plain")
        XCTAssertEqual(JourneyChoiceRanking.recommended([plain, choice("bike", 2_220, rentals: 1, corridor: nil)], listed: ["bike", "plain"]).first, "bike")
    }
    /// 12:44 on a Saturday, 國父紀念館 to 內湖站: the metro with one change and two buses were about as good, and each time
    /// the other of them came first, the bicycle to the metro was recommended or was not: four times in three minutes.
    func testABicycleIsNotRecommendedAndDroppedWithEveryTurnOfTwoWaysAboutAsGood() {
        func lead(_ times: (bike: Double, buses: Double, metro: Double), _ listed: [String]) -> [String] {
            JourneyChoiceRanking.recommended([
                JourneyChoice(id: "bike", group: "bike", elapsed: times.bike, walking: 600, waiting: 210, transfers: 0, rentals: 1, unknownWaits: 0),
                JourneyChoice(id: "buses", group: "buses", elapsed: times.buses, walking: 488, waiting: 560, transfers: 1, rentals: 0, unknownWaits: 0),
                JourneyChoice(id: "metro", group: "metro", elapsed: times.metro, walking: 1_029, waiting: times.metro - 2_261, transfers: 1, rentals: 0, unknownWaits: 0)], listed: listed)
        }
        let recorded: [(bike: Double, buses: Double, metro: Double)] = [(2_515, 2_880, 2_693), (2_515, 2_865, 2_678), (2_422, 2_880, 2_663), (2_422, 2_865, 2_648),
            (2_422, 2_880, 2_633), (2_422, 2_790, 2_603), (2_422, 2_758, 2_571), (2_422, 2_775, 2_558), (2_422, 2_790, 2_543)]
        var shown: [String] = [], leads: [String] = []
        for times in recorded { shown = lead(times, shown); leads.append(shown[0]) }
        XCTAssertEqual(Set(leads), ["metro"], "\(leads)")
        XCTAssertEqual(Set(recorded.map { lead($0, [])[0] }), ["metro"], "Each search on its own says the same")
        XCTAssertEqual(lead((2_422, 3_675, 2_860), shown)[0], "bike", "The train is gone: seven minutes are worth a bicycle")
    }
    /// From 30 December to 1 January a bicycle to the same station was taken for the same way there, and left out of the list.
    func testABicycleToTheSameStationIsAChoiceOfItsOwn() {
        func choice(_ id: String, _ elapsed: Double, walk: Double, rentals: Int) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: elapsed, walking: walk, waiting: 120, transfers: 0, rentals: rentals, unknownWaits: 0, corridor: "a>b", lines: "G|" + id)
        }
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("walk", 2_000, walk: 900, rentals: 0), choice("cycle", 1_850, walk: 300, rentals: 1)]), ["walk", "cycle"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("walk", 2_100, walk: 900, rentals: 0), choice("cycle", 1_750, walk: 300, rentals: 1),
                                                         choice("both", 1_400, walk: 60, rentals: 2)]).count, 3)
    }

    /// 08:19, Ren'ai Road to Neihu: three ways with a YouBike in 41 to 47 minutes, and the 56 minutes without one were left out.
    func testAWayWithoutABicycleStandsBesideTheBicycles() {
        func choice(_ id: String, _ minutes: Double, walk: Double, rentals: Int, changes: Int = 0) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: minutes * 60, walking: walk * 60, waiting: 240, transfers: changes, rentals: rentals, unknownWaits: 0)
        }
        let bicycles = [choice("metro", 41, walk: 8, rentals: 1), choice("630", 47, walk: 7, rentals: 1), choice("trunk", 43, walk: 9, rentals: 1)]
        XCTAssertEqual(Array(JourneyChoiceRanking.recommended(bicycles + [choice("plain", 57, walk: 12, rentals: 0, changes: 1)]).prefix(2)), ["metro", "plain"])
        XCTAssertFalse(JourneyChoiceRanking.recommended(bicycles + [choice("plain", 90, walk: 12, rentals: 0, changes: 1)]).contains("plain"), "Not one that takes more than twice as long")
        XCTAssertEqual(JourneyChoiceRanking.recommended(bicycles + [choice("plain", 42, walk: 15, rentals: 0, changes: 1)]).first, "plain", "As quick without a bicycle: it leads")
    }

    func testProgressiveCandidatesDoNotChangeTheCompleteSearch() {
        let (metadata,bikes,counts) = fixture(), planner = MultimodalPlanner(metadata:metadata)
        let log = Preliminary()
        let complete = planner.plan(from:a,to:d,maximumWalk:100,limit:36,at:date,
            bikeNetwork:bikes,bikeAvailability:counts,onPreliminary: { log.record($0) })
        let normal = planner.plan(from:a,to:d,maximumWalk:100,limit:36,at:date,bikeNetwork:bikes,bikeAvailability:counts)
        XCTAssertFalse(log.stages.isEmpty)
        XCTAssertTrue(log.stages.allSatisfy { !$0.isEmpty && $0.count <= 3 })
        XCTAssertEqual(complete.map(\.id),normal.map(\.id))
        XCTAssertTrue(log.stages.flatMap { $0 }.allSatisfy { !$0.rides.isEmpty && $0.rides.allSatisfy { $0.stops.count >= 2 } })
    }
    func testBicycleIsAShortTransitFeederRatherThanTheMainLeg() {
        XCTAssertTrue(TransitBikePolicy.isTransitLed(transitSeconds:1200,rideSeconds:[240],rideMeters:[900]))
        XCTAssertFalse(TransitBikePolicy.isTransitLed(transitSeconds:300,rideSeconds:[720],rideMeters:[2400]))
        XCTAssertFalse(TransitBikePolicy.isTransitLed(transitSeconds:1200,rideSeconds:[180,180],rideMeters:[700,700]))
        XCTAssertFalse(TransitBikePolicy.isTransitLed(transitSeconds:0,rideSeconds:[300],rideMeters:[1200]))
    }
    func testPracticalTransitLeadsWhileFasterMultipleRentalsRemainAvailable() {
        let bus = JourneyChoice(id:"bus",group:"bus",elapsed:2580,walking:600,waiting:300,transfers:0,rentals:0,unknownWaits:0)
        let heavy = JourneyChoice(id:"double-rental",group:"O-bikes",elapsed:2040,walking:300,waiting:120,
            transfers:0,rentals:2,unknownWaits:0,transitLed:false)
        let short = JourneyChoice(id:"short-feeder",group:"BR-bike",elapsed:2100,walking:180,waiting:120,
            transfers:0,rentals:1,unknownWaits:0,transitLed:true)
        XCTAssertEqual(JourneyChoiceRanking.recommended([heavy,bus]).first,"bus")
        XCTAssertTrue(JourneyChoiceRanking.recommended([heavy,bus]).contains("double-rental"))
        XCTAssertEqual(JourneyChoiceRanking.recommended([bus,short]).first,"short-feeder")
        XCTAssertEqual(JourneyChoiceRanking.recommended([heavy]),["double-rental"])
    }
    func testTransitFeederLookupDoesNotOfferTheLongRideAllowedForStandaloneCycling() {
        let (_,bikes,counts) = fixture(), preferences = LiveSettings.Planning()
        let general = BikeRouting.connections(from:a,to:c,network:bikes,availability:counts,preferences:preferences,at:date)
        let feeder = BikeRouting.feederConnections(from:a,to:c,network:bikes,availability:counts,preferences:preferences,at:date)
        XCTAssertFalse(general.isEmpty)
        XCTAssertTrue(feeder.isEmpty)
        XCTAssertFalse(BikeRouting.feederConnections(from:a,to:b,network:bikes,availability:counts,preferences:preferences,at:date).isEmpty)
    }
    let a = Coordinate(latitude:25.04,longitude:121.54)
    let b = Coordinate(latitude:25.04,longitude:121.555)
    let c = Coordinate(latitude:25.06,longitude:121.58)
    let d = Coordinate(latitude:25.06,longitude:121.595)
    var date: Date { ISO8601DateFormatter().date(from:"2026-10-16T01:23:00Z")! }
    func fixture() -> (TransitMetadata,BikeNetwork,BikeAvailability) {
        var metadata = TransitMetadata()
        let route = BusRoute(id:"bus",parentID:"bus",name:"公車",variantName:"",departure:"上車",destination:"下車")
        metadata.routes[route.id] = route
        for (i,point) in [b,c].enumerated() {
            let id = "stop-\(i)", station = "station-\(i)"
            let stop = BusStop(id:id,routeID:route.id,stationID:station,name:id,direction:"0",sequence:i,coordinate:point)
            metadata.stops[id] = stop;metadata.paths[route.id,default:[]].append(StopReference(stopID:id,sequence:i))
            metadata.stations[station] = Station(id:station,name:station,coordinate:point,address:"",bearing:"E",stopIDs:[id])
        }
        metadata.rebuildRouteCatalog()
        let stations = [a,b,c,d].enumerated().map { BikeStation(id:"bike-\($0.offset)",name:"站\($0.offset)",coordinate:$0.element,capacity:30) }
        let network = BikeNetwork(stations:stations)
        let counts = BikeAvailability(docks:Dictionary(uniqueKeysWithValues:stations.map {
            ($0.id,BikeDock(stationID:$0.id,rentable:8,returnable:8,capacity:30,active:true,observedAt:date))
        }),receivedAt:date)
        return (metadata,network,counts)
    }
    func testBikeAccessAndEgressParticipateBeforeWalkingRadiusRejectsTheBus() throws {
        let (metadata,bikes,counts) = fixture(), planner = MultimodalPlanner(metadata:metadata)
        XCTAssertTrue(planner.plan(from:a,to:d,maximumWalk:100,at:date).isEmpty)
        let trips = planner.plan(from:a,to:d,maximumWalk:100,limit:36,at:date,bikeNetwork:bikes,bikeAvailability:counts)
        let connected = try XCTUnwrap(trips.first { $0.bikeConnections[0] != nil && $0.bikeConnections[1] != nil })
        XCTAssertEqual(connected.rides.count,1)
        XCTAssertEqual(connected.rides[0].route.id,"bus")
        XCTAssertEqual(connected.planningWalkSeconds[0],try XCTUnwrap(connected.bikeConnections[0]).totalSeconds,accuracy:0.001)
        XCTAssertEqual(connected.withEndpointDistances(access:10,egress:20).bikeConnections.count,2)
        XCTAssertTrue(connected.id.contains("bikes-"))
    }
    func testUnknownEmptyOrStaleSupplyCannotCreateReachableConnections() {
        let (metadata,bikes,counts) = fixture(), planner = MultimodalPlanner(metadata:metadata)
        for availability in [Optional<BikeAvailability>.none, .some(.init()), .some(counts)] {
            let queryDate = availability?.isEmpty == false ? date.addingTimeInterval(1800) : date
            XCTAssertTrue(planner.plan(from:a,to:d,maximumWalk:100,at:queryDate,
                bikeNetwork:bikes,bikeAvailability:availability).isEmpty)
        }
    }
    func testIndexedTwoBusJourneyRetainsCyclingAtBothEnds() throws {
        var (metadata,bikes,counts) = fixture()
        let mid = Coordinate(latitude:25.05,longitude:121.57)
        let firstID = "stop-1"
        metadata.stops[firstID] = BusStop(id:firstID,routeID:"bus",stationID:"station-1",name:"轉車",direction:"0",sequence:1,coordinate:mid)
        metadata.stations["station-1"] = Station(id:"station-1",name:"轉車",coordinate:mid,address:"",bearing:"E",stopIDs:[firstID])
        let route = BusRoute(id:"second",parentID:"second",name:"第二班",variantName:"",departure:"轉車",destination:"下車")
        metadata.routes[route.id] = route
        for (index,point) in [mid,c].enumerated() {
            let id = "second-\(index)", station = "second-station-\(index)"
            metadata.stops[id] = BusStop(id:id,routeID:route.id,stationID:station,name:id,direction:"0",sequence:index,coordinate:point)
            metadata.paths[route.id,default:[]].append(StopReference(stopID:id,sequence:index))
            metadata.stations[station] = Station(id:station,name:station,coordinate:point,address:"",bearing:"E",stopIDs:[id])
        }
        metadata.rebuildRouteCatalog()
        let trips = MultimodalPlanner(metadata:metadata).plan(from:a,to:d,maximumWalk:100,limit:54,at:date,bikeNetwork:bikes,bikeAvailability:counts)
        let connected = try XCTUnwrap(trips.first { $0.rides.count == 2 && $0.bikeConnections[0] != nil && $0.bikeConnections[2] != nil })
        XCTAssertEqual(connected.rides.map { $0.route.id },["bus","second"])
        XCTAssertEqual(connected.planningWalkSeconds.count,3)
    }
    func testPerQueryDockLookupCachePreservesAllStationPairResults() {
        let (_,network,counts) = fixture(), preferences = LiveSettings.Planning()
        let cached = BikeConnectionSearch(network:network,availability:counts,preferences:preferences,at:date)
        for (start,end) in [(a,b),(c,d),(a,d),(a,b)] {
            let plain = BikeRouting.connections(from:start,to:end,network:network,availability:counts,preferences:preferences,at:date,limit:3)
            XCTAssertEqual(cached.connections(from:start,to:end,limit:3),plain)
        }
    }
    func testWalkingAndCyclingAccessKeepTheirOwnReachableDepartureAndNoRentalAlternative() throws {
        let (metadata,bikes,counts) = fixture()
        let estimates = EstimateFeed(seconds:["bus:stop-0":1000],updatedAt:date)
        let result = MultimodalPlanner(metadata:metadata).plan(from:a,to:d,maximumWalk:2000,limit:54,
            estimates:estimates,at:date,bikeNetwork:bikes,bikeAvailability:counts)
        let foot = try XCTUnwrap(result.first { $0.bikeConnections.isEmpty })
        let bicycle = try XCTUnwrap(result.first { $0.bikeConnections[0] != nil })
        XCTAssertTrue(TripRanking.assessment(foot,estimates:estimates,at:date).missedFirstArrival)
        XCTAssertFalse(TripRanking.assessment(bicycle,estimates:estimates,at:date).missedFirstArrival)
        XCTAssertTrue(result.contains { $0.bikeConnections.isEmpty },"A fast rental must not erase the no-rental search bound")
    }
    func testSeveralDockPairsSurviveUntilActualStreetVerification() {
        let (_,original,counts) = fixture()
        let extra = BikeStation(id:"alternative",name:"另一站",coordinate:Coordinate(latitude:a.latitude,longitude:a.longitude+0.001),capacity:30)
        let bikes = BikeNetwork(stations:original.stations+[extra])
        var docks = counts.docks
        docks[extra.id] = BikeDock(stationID:extra.id,rentable:8,returnable:8,capacity:30,active:true,observedAt:date)
        let result = BikeRouting.connections(from:a,to:b,network:bikes,availability:.init(docks:docks,receivedAt:date),at:date,limit:3)
        XCTAssertGreaterThanOrEqual(result.count,2)
        XCTAssertEqual(Set(result.map(BikeRouting.pairID)).count,result.count)
    }
    func testSparseFutureSupplyChangesPreferenceWithoutChangingRideTime() throws {
        let (_,bikes,counts) = fixture()
        let connection = try XCTUnwrap(BikeRouting.connection(from:a,to:b,network:bikes,availability:counts,at:date))
        var docks = counts.docks
        docks[connection.dropoff.id] = BikeDock(stationID:connection.dropoff.id,rentable:8,returnable:2,capacity:30,active:true,observedAt:date)
        let sparse = BikeAvailability(docks:docks,receivedAt:date)
        let now = BikeRouting.supplyPenalty(connection,availability:sparse,at:date)
        let later = BikeRouting.supplyPenalty(connection,availability:sparse,pickupAfter:1200,at:date)
        XCTAssertGreaterThan(later,now)
        XCTAssertGreaterThan(now,BikeRouting.supplyPenalty(connection,availability:counts,at:date))
        XCTAssertEqual(connection.totalSeconds,connection.accessSeconds+connection.rideSeconds+connection.egressSeconds+connection.handlingSeconds)
    }
    func testAllModesUseTheSameConvenienceAndElapsedComparison() {
        let choices = [
            JourneyChoice(id:"bus",group:"bus",elapsed:1200,walking:120,waiting:60,transfers:0,rentals:0,unknownWaits:0),
            JourneyChoice(id:"bike",group:"bike",elapsed:1170,walking:90,waiting:0,transfers:0,rentals:1,unknownWaits:0),
            JourneyChoice(id:"walk",group:"walk",elapsed:1800,walking:1800,waiting:0,transfers:0,rentals:0,unknownWaits:0)]
        XCTAssertEqual(JourneyChoiceRanking.recommended(choices).first,"bus")
        let fast = JourneyChoice(id:"bike-fast",group:"bike-fast",elapsed:900,walking:90,waiting:0,transfers:0,rentals:1,unknownWaits:0)
        XCTAssertEqual(JourneyChoiceRanking.recommended(choices+[fast]).first,"bike-fast")
        XCTAssertTrue(JourneyChoiceRanking.recommended(choices+[fast]).contains("bus"))
    }
    func testTransferMarginsReflectPlatformChangesAndUpstreamUncertainty() {
        XCTAssertEqual(ConnectionTiming.buffer(first:true,walking:0),0)
        XCTAssertEqual(ConnectionTiming.buffer(first:true,walking:300),60)
        let same = ConnectionTiming.buffer(first:false,walking:60,from:.metro,to:.metro,internalTransfer:true,samePlatform:true)
        let internalWalk = ConnectionTiming.buffer(first:false,walking:300,from:.metro,to:.metro,internalTransfer:true)
        let outside = ConnectionTiming.buffer(first:false,walking:300,from:.metro,to:.bus)
        XCTAssertLessThan(same,internalWalk);XCTAssertLessThan(internalWalk,outside)
        XCTAssertGreaterThan(ConnectionTiming.buffer(first:false,walking:300,previousSpread:300),outside)
    }
    func testABikeRentalMustSaveRealTimeToLeadButStaysOffered() {
        // A bike that only replaces a walk at almost the same pace: the plain route leads.
        let metro = JourneyChoice(id:"metro",group:"BL",elapsed:1440,walking:1020,waiting:180,transfers:0,rentals:0,unknownWaits:0)
        let feeder = JourneyChoice(id:"bus+bike",group:"bus-bike",elapsed:1320,walking:120,waiting:300,transfers:0,rentals:1,unknownWaits:0)
        let ranked = JourneyChoiceRanking.recommended([metro,feeder])
        XCTAssertEqual(ranked.first,"metro")
        XCTAssertTrue(ranked.contains("bus+bike"),"The cycling route stays offered")
        // Five minutes or more is worth the rental.
        let faster = JourneyChoice(id:"fast-bike",group:"bus-bike",elapsed:1080,walking:120,waiting:300,transfers:0,rentals:1,unknownWaits:0)
        XCTAssertEqual(JourneyChoiceRanking.recommended([metro,faster]).first,"fast-bike")
        // So is a rental that spares a much longer walk.
        let farWalk = JourneyChoice(id:"far-walk",group:"BL",elapsed:1440,walking:1500,waiting:180,transfers:0,rentals:0,unknownWaits:0)
        XCTAssertEqual(JourneyChoiceRanking.recommended([farWalk,feeder]).first,"bus+bike")
    }
    func testADirectBusWithoutATimetableIsWeighedAgainstARentalInsteadOfASlowerTransfer() {
        // 大安森林公園→萬華龍山寺: cycling to the metro is quickest, a direct bus with no published
        // departures is almost as quick, and a bus-then-metro trip with known waits is slower still.
        let bike = JourneyChoice(id:"bike+BL",group:"BL",elapsed:1914,walking:240,waiting:180,transfers:0,rentals:1,unknownWaits:0)
        let direct = JourneyChoice(id:"bus 38",group:"38",elapsed:2007,walking:660,waiting:300,transfers:0,rentals:0,unknownWaits:1)
        let transfer = JourneyChoice(id:"bus+BL",group:"bus-BL",elapsed:2100,walking:600,waiting:300,transfers:1,rentals:0,unknownWaits:0)
        let ranked = JourneyChoiceRanking.recommended([bike,direct,transfer])
        XCTAssertEqual(ranked.first,"bus 38","A rental saving under five minutes, even with the unknown wait counted, does not lead")
        XCTAssertTrue(ranked.contains("bike+BL"))
        // With the unknown wait counted the rental saves five minutes, so it leads.
        let slowDirect = JourneyChoice(id:"bus 38",group:"38",elapsed:2150,walking:660,waiting:300,transfers:0,rentals:0,unknownWaits:1)
        XCTAssertEqual(JourneyChoiceRanking.recommended([bike,slowDirect,transfer]).first,"bike+BL")
    }
    func testAnUnpredictableWaitIsNamedAsTheReasonARouteIsNotFirst() {
        let known = JourneyChoice(id:"617",group:"617",elapsed:2040,walking:240,waiting:300,transfers:0,rentals:0,unknownWaits:0)
        let unknown = JourneyChoice(id:"617副",group:"617副",elapsed:1980,walking:60,waiting:300,transfers:0,rentals:0,unknownWaits:1)
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for:unknown,versus:known),"少走 3 分，等車時間不確定")
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for:known,versus:unknown),"等車時間較確定，多走 3 分")
        // 13:46: 「慢 55 分」 under 「行程約 46 分」 and 「快 55 分」 beside 43: fifty of them were a wait the card does not count.
        let metro = JourneyChoice(id:"BL>BR",group:"BL",elapsed:2_573,walking:1_029,waiting:313,transfers:1,rentals:0,unknownWaits:0)
        let buses = JourneyChoice(id:"270>630",group:"270",elapsed:5_851,walking:302,waiting:3_110,transfers:1,rentals:0,unknownWaits:1)
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for:buses,versus:metro),"少走 12 分，等車時間不確定")
        XCTAssertEqual(JourneyChoiceRanking.headline(for:metro,versus:buses),"等車時間較確定", "Still worth pointing out")
        XCTAssertEqual(JourneyChoiceRanking.reason(for:metro,comparedTo:buses),"等車時間較確定")
        // Neither wait is known: both cards print the travel alone, 46 and 43 minutes here.
        let other = JourneyChoice(id:"270>204",group:"270",elapsed:3_200,walking:302,waiting:640,transfers:1,rentals:0,unknownWaits:1)
        XCTAssertEqual(JourneyChoiceRanking.headline(for:other,versus:buses),"快 3 分")
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for:buses,versus:other),nil)
        // A bus whose wait is a guess, when the chosen one is half an hour away: no minutes are promised.
        let late = JourneyChoice(id:"late",group:"18",elapsed:4_200,walking:300,waiting:1_800,transfers:0,rentals:0,unknownWaits:0)
        let guess = JourneyChoice(id:"guess",group:"20",elapsed:2_400,walking:300,waiting:300,transfers:0,rentals:0,unknownWaits:1)
        XCTAssertEqual(JourneyChoiceRanking.headline(for:guess,versus:late),"可能較快")
        XCTAssertNil(JourneyChoiceRanking.headline(for:late,versus:late))
    }
    /// 14:19, Ren'ai Road to Neihu: three recommendations in a minute, each a bus that left before anyone was out of the door.
    func testARouteWhoseBusIsAboutToLeaveGivesWayBeforeItHasGone() throws {
        func choice(_ id: String, _ elapsed: Double, slack: Double? = nil, next: Double = 1_200, corridor: String? = nil) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: elapsed, walking: 300, waiting: 200, transfers: 1, rentals: 0, unknownWaits: 0, corridor: corridor,
                          haste: slack.map { .init(chance: 1 - $0 / TripRanking.Haste.settingOut, cost: next) })
        }
        let metro = choice("metro", 2_820)
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("270", 2_580), metro]).first, "270")
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("270", 2_580, slack: 110), metro]).first, "270", "Nearly two minutes to get going are enough")
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("270", 2_580, slack: 30), metro]), ["metro", "270"], "Listed still, for whoever runs")
        // Counted in by degrees, it weighs at the last second what the trip after it does a second later.
        let last = try XCTUnwrap(JourneyChoiceRanking.weighed([choice("270", 2_580, slack: 0)]).first)
        XCTAssertEqual(last.elapsed + last.haste, 3_780, accuracy: 0.1)
        XCTAssertNil(JourneyChoiceRanking.tradeoff(for: choice("red", 2_820, slack: 0, next: 360), versus: metro), "The train after it will do")
        // A bus five minutes behind it on the same road takes the rider as well.
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("270", 2_580, slack: 30, corridor: "a>b"), choice("204", 2_700, corridor: "a>b"), metro]).first, "270")
        let weighed = JourneyChoiceRanking.weighed([choice("270", 2_580, slack: 30), metro])
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for: weighed[0], versus: weighed[1]), "快 4 分，這班車要趕")
        XCTAssertEqual(JourneyChoiceRanking.headline(for: weighed[1], versus: weighed[0]), "不用趕車")
        XCTAssertEqual(JourneyChoiceRanking.reason(for: weighed[1], comparedTo: weighed[0]), "不用趕車")
    }
    func testATripThatHangsOnATightChangeHasToSaveMoreThanItRisks() {
        func choice(_ id: String, _ elapsed: Double, chance: Double? = nil, transfers: Int = 1) -> JourneyChoice {
            JourneyChoice(id: id, group: id, elapsed: elapsed, walking: 300, waiting: 200, transfers: transfers, rentals: 0, unknownWaits: 0,
                          change: chance.map { .init(chance: $0, cost: 2_400) })
        }
        let metro = choice("metro", 2_820), buses = choice("288+278", 2_700, chance: 0.2)
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("288+278", 2_700), metro]).first, "288+278")
        XCTAssertEqual(JourneyChoiceRanking.recommended([buses, metro]), ["metro", "288+278"])
        XCTAssertEqual(JourneyChoiceRanking.recommended([choice("288+278", 2_220, chance: 0.2), metro]).first, "288+278", "Ten minutes are worth the risk of eight")
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for: buses, versus: metro), "快 2 分，轉車很趕")
        XCTAssertEqual(JourneyChoiceRanking.reason(for: metro, comparedTo: buses), "轉車不趕")
        XCTAssertEqual(JourneyChoiceRanking.reason(for: choice("direct", 2_820, transfers: 0), comparedTo: buses), "多花 2 分，少轉乘 1 次")
    }
    func testAlternativesSayWhatTheyGainAndWhatTheyCost() {
        let metro = JourneyChoice(id:"metro",group:"BL",elapsed:1440,walking:1020,waiting:180,transfers:0,rentals:0,unknownWaits:0)
        let feeder = JourneyChoice(id:"bus+bike",group:"bus-bike",elapsed:1320,walking:120,waiting:300,transfers:0,rentals:1,unknownWaits:0)
        let transfer = JourneyChoice(id:"transfer",group:"R-BR",elapsed:1200,walking:600,waiting:240,transfers:1,rentals:0,unknownWaits:0)
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for:feeder,versus:metro),"少走 15 分，要借還 YouBike")
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for:metro,versus:feeder),"不用借還車，多走 15 分")
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for:transfer,versus:metro),"快 4 分，多轉乘 1 次")
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for:metro,versus:transfer),"不用轉乘，慢 4 分")
        XCTAssertNil(JourneyChoiceRanking.tradeoff(for:metro,versus:metro))
        // At night the first bus of the morning is not "four hours slower" than a taxi now.
        let taxi = JourneyChoice(id:"taxi",group:"taxi",elapsed:1260,walking:0,waiting:0,transfers:0,rentals:0,unknownWaits:0,drives:true,hailed:true)
        let morning = JourneyChoice(id:"630",group:"630",elapsed:16_320,walking:600,waiting:180,transfers:0,rentals:0,unknownWaits:0,idle:13_680)
        XCTAssertEqual(JourneyChoiceRanking.tradeoff(for:morning,versus:taxi),"不用搭計程車，多走 10 分")
    }
    func testABetterRouteIsAnnouncedWithTheDifferenceTheCardsShow() {
        func choice(_ id: String, _ elapsed: Double, walking: Double = 300, transfers: Int = 0, rentals: Int = 0) -> JourneyChoice {
            JourneyChoice(id:id,group:id,elapsed:elapsed,walking:walking,waiting:120,transfers:transfers,rentals:rentals,unknownWaits:0)
        }
        // 21 分 and 18 分 on the cards, although the seconds are only 2.6 minutes apart.
        XCTAssertEqual(JourneyChoiceRanking.headline(for:choice("rail",1_050),versus:choice("bike",1_206,rentals:1)),"快 3 分")
        XCTAssertEqual(JourneyChoiceRanking.headline(for:choice("rail",1_200),versus:choice("bike",1_190,rentals:1)),"不用借還車")
        XCTAssertEqual(JourneyChoiceRanking.headline(for:choice("direct",1_200),versus:choice("change",1_200,transfers:1)),"不用轉乘")
        XCTAssertEqual(JourneyChoiceRanking.headline(for:choice("near",1_200),versus:choice("far",1_200,walking:720)),"少走 7 分")
        XCTAssertNil(JourneyChoiceRanking.headline(for:choice("a",1_200),versus:choice("b",1_230)))
    }
    func testAlternativeSuggestionsRequireMeaningfulSavingsOrAnUnavailableConnection() {
        XCTAssertFalse(JourneyRevisionPolicy.shouldOffer(current:1800,alternative:1740,currentUsable:true))
        XCTAssertTrue(JourneyRevisionPolicy.shouldOffer(current:1800,alternative:1500,currentUsable:true))
        XCTAssertTrue(JourneyRevisionPolicy.shouldOffer(current:1800,alternative:2000,currentUsable:false))
        XCTAssertFalse(JourneyRevisionPolicy.shouldOffer(current:1800,alternative:4000,currentUsable:false))
    }
    func testFrozenFullCityPlanningIncludesBikeCorridorsWithinInteractiveTime() throws {
        guard let directory = ProcessInfo.processInfo.environment["BUS_LIVE_FEEDS_DIRECTORY"] else {
            throw XCTSkip("Exact bundled catalog is exercised in the explicit catalog audit")
        }
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var feeds: [String:Data] = [:]
        for name in ["GetRoute","GetStop","GetPathDetail","GetBusShape"] {
            feeds[name] = try Data(contentsOf:URL(fileURLWithPath:directory).appendingPathComponent(name+".json"))
        }
        var metadata = try FeedDecoder.metadata(feeds:feeds)
        let metro = try MetroNetwork(data:Data(contentsOf:root.appendingPathComponent("TaipeiBus/MetroNetwork.json")))
        metro.attach(to:&metadata)
        metadata.officialTravelTimes = try OfficialTravelTimes(data:Data(contentsOf:root.appendingPathComponent("TaipeiBus/OfficialTravelTimes.json")))
        let bikes = try BikeNetwork(data:Data(contentsOf:root.appendingPathComponent("TaipeiBus/BikeNetwork.json")))
        let counts = BikeAvailability(docks:Dictionary(uniqueKeysWithValues:bikes.stations.map {
            ($0.id,BikeDock(stationID:$0.id,rentable:8,returnable:8,capacity:$0.capacity,active:true,observedAt:date))
        }),receivedAt:date)
        let planner = MultimodalPlanner(metadata:metadata)
        var cases = [(Coordinate(latitude:25.083,longitude:121.594),Coordinate(latitude:25.02036,longitude:121.53992)),
                     (Coordinate(latitude:25.0192,longitude:121.539),Coordinate(latitude:25.0434,longitude:121.5062))]
        let north = try XCTUnwrap(metro.stations.first { $0.code == "R22A" })
        let south = try XCTUnwrap(metro.stations.first { $0.code == "G03A" })
        cases.append((north.coordinate,south.coordinate))
        for (index,points) in cases.enumerated() {
            let (start,end) = points
            let started = ProcessInfo.processInfo.systemUptime
            let result = planner.plan(from:start,to:end,maximumWalk:1200,limit:54,at:date,bikeNetwork:bikes,bikeAvailability:counts)
            let elapsed = ProcessInfo.processInfo.systemUptime-started
            XCTAssertFalse(result.isEmpty)
            XCTAssertTrue(result.contains { !$0.bikeConnections.isEmpty })
            XCTAssertTrue(result.contains { $0.bikeConnections.isEmpty && $0.rides.allSatisfy { $0.route.mode != .bus } },
                "A reasonable rail route without a rental must remain available")
            if index == 1 {
                XCTAssertTrue(result.contains { $0.bikeConnections.isEmpty && $0.rides.count == 1 &&
                    $0.rides[0].boarding.stationID == "metro:TRTC:G07" && $0.rides[0].alighting.stationID == "metro:TRTC:G12" })
            }
            XCTAssertTrue(result.allSatisfy { $0.planningWalkSeconds.count == $0.rides.count+1 })
            print("INTEGRATED_CITY case=\(index) controlled_supply=true official_profiles=true routes=\(metadata.routes.count) choices=\(result.count) cycling=\(result.filter { !$0.bikeConnections.isEmpty }.count) seconds=\(elapsed)")
#if !DEBUG
            XCTAssertLessThan(elapsed,8,"A city-wide search must remain interactive")
#endif
        }
    }
}

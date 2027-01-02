import XCTest
#if canImport(MapKit)
import MapKit
#endif
@testable import TransitCore

final class MetroIntegrationTests: XCTestCase {
    private func network() throws -> MetroNetwork {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try MetroNetwork(data: Data(contentsOf: root.appendingPathComponent("TaipeiBus/MetroNetwork.json")))
    }
    private func noon() -> Date { ISO8601DateFormatter().date(from: "2026-10-08T04:00:00Z")! }
    private func trips(_ from: String, _ to: String, at date: Date? = nil) throws -> [TransitTrip] {
        let metro = try network(); var metadata = TransitMetadata(); metro.attach(to: &metadata)
        let a = try XCTUnwrap(metro.stations.first { $0.code == from }), b = try XCTUnwrap(metro.stations.first { $0.code == to })
        return MultimodalPlanner(metadata: metadata).plan(from: a.coordinate, to: b.coordinate,
            maximumWalk: 200, limit: 12, at: date ?? noon())
    }
    func testActualOfficialNetworkIsCompleteAndSearchable() throws {
        let metro = try network(); var metadata = TransitMetadata(); metro.attach(to: &metadata)
        let taipei = metro.stations.filter { ["TRTC", "NTMC"].contains($0.operatorID) }
        XCTAssertEqual(metro.lines.count, 17); XCTAssertEqual(metro.stations.count, 294)
        XCTAssertEqual(taipei.count, 148); XCTAssertEqual(taipei.flatMap(\.exits).count, 486)
        XCTAssertTrue(metadata.stationSearch.search("BR19", near: .taipei).contains { $0.mode == .metro && $0.name == "內湖" })
        XCTAssertTrue(metadata.stationSearch.search("Neihu", near: .taipei).contains { $0.mode == .metro && $0.name == "內湖" })
        XCTAssertEqual(metadata.routeCatalog.search("mrt").count,17)
        XCTAssertEqual(metadata.routeCatalog.search("Brown Line").first?.route.lineCode,"BR")
        XCTAssertEqual(metadata.routeCatalog.search("紅線").first?.route.lineCode,"R")
        for pattern in metro.patterns {
            XCTAssertGreaterThan(pattern.coordinates.count, pattern.stationIDs.count)
            XCTAssertEqual(metadata.orderedStops(routeID: pattern.id, direction: pattern.direction).count, pattern.stationIDs.count)
            XCTAssertEqual(metadata.journey(routeID:pattern.id,direction:pattern.direction)?.anchors.count,pattern.stationIDs.count)
        }
    }
    func testEveryExitHasTheNumberOnItsSignOrIsTheOnlyOne() throws {
        let metro = try network()
        func numbers(_ code: String) throws -> [String?] {
            try XCTUnwrap(metro.stations.first { $0.code == code }).exits.map(\.number)
        }
        XCTAssertEqual(try numbers("BL12"), ["M1", "M2", "M3", "M4", "M5", "M6", "M7", "M8"])
        XCTAssertTrue(try numbers("BL23").contains("2A"))
        XCTAssertEqual(try numbers("BR06"), [nil])
        for station in metro.stations where station.exits.count > 1 {
            // The airport line also lists the passages to the Circular Line and the terminal, which have names.
            let signs = station.exits.compactMap(\.number), named = station.exits.filter { !$0.name.hasPrefix("出口") }.count
            XCTAssertEqual(Set(signs).count + (station.operatorID == "TYMC" ? named : 0), station.exits.count, station.name)
        }
    }
    func testNeihuToZhongxiaoFuxingUsesDirectWenhuTrainAndOfficialSeconds() throws {
        let result = try trips("BR19", "BR10"), first = try XCTUnwrap(result.first)
        XCTAssertEqual(first.rides.count, 1); XCTAssertEqual(first.rides[0].route.lineCode, "BR")
        XCTAssertEqual(first.rides[0].boarding.name, "內湖"); XCTAssertEqual(first.rides[0].alighting.name, "忠孝復興")
        XCTAssertGreaterThan(first.rideSeconds[0], 600); XCTAssertLessThan(first.rideSeconds[0], 1800)
        XCTAssertNotNil(first.rides[0].railService?.headway)
        let assessment = TripRanking.assessment(first, estimates: .init(), at: noon())
        XCTAssertLessThan(assessment.elapsedSeconds, 2400)
        XCTAssertEqual(assessment.waits[0].evidence, .headway)
    }
    func testShuttleNeedsRealTransferAndCannotBeJoinedIntoDirectRide() throws {
        let result = try trips("R22A", "R10"), first = try XCTUnwrap(result.first)
        XCTAssertGreaterThanOrEqual(first.transfers, 1)
        XCTAssertEqual(first.rides[0].boarding.name, "新北投")
        XCTAssertEqual(first.rides[0].alighting.name, "北投")
        XCTAssertEqual(first.rides[1].boarding.name, "北投")
        XCTAssertEqual(first.walkingDistances.count, first.rides.count + 1)
    }
    func testNobodyIsAskedToChangeTrainsOntoAServiceTheyCouldHaveBoardedAtTheStart() throws {
        // Short-turn trains made "板南線 → 板南線" an option: the second train also calls where the first was boarded.
        let metro = try network(); var metadata = TransitMetadata(); metro.attach(to: &metadata)
        for (from, to) in [("BR19", "BL12"), ("BL22", "BL01"), ("R05", "R28")] {
            let found = try trips(from, to)
            XCTAssertFalse(found.isEmpty, from + "-" + to)
            for trip in found {
                for (first, second) in zip(trip.rides, trip.rides.dropFirst()) where first.route.lineCode == second.route.lineCode {
                    let calls = metadata.orderedStops(routeID: second.route.id, direction: second.direction).map(\.stationID)
                    XCTAssertFalse(calls.contains(first.boarding.stationID), first.boarding.name + " → " + second.alighting.name)
                }
            }
        }
    }
    func testStationPageTellsServicesOfOneLineApart() throws {
        // 市政府 listed 往頂埔 twice and never 往亞東醫院: both rows carried the same identity.
        let metro = try network(); var metadata = TransitMetadata(); metro.attach(to: &metadata)
        let code = try XCTUnwrap(metro.stations.first { $0.code == "BL18" })
        let station = try XCTUnwrap(metadata.stations[code.id])
        let rows = StationArrival.rows(station: station, metadata: metadata, snapshot: TransitSnapshot(), now: noon())
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
        let ends = Set(rows.compactMap { row in row.route?.destination(direction: row.stop.direction) })
        XCTAssertEqual(ends, ["南港展覽館", "頂埔", "亞東醫院"])
    }
    func testOrangeBranchesTransferAtActualInterchange() throws {
        let first = try XCTUnwrap(trips("O54", "O21").first)
        XCTAssertEqual(first.rides[0].boarding.name, "蘆洲")
        XCTAssertGreaterThanOrEqual(first.transfers, 1)
        XCTAssertFalse(first.rides.contains { $0.boarding.name == "蘆洲" && $0.alighting.name == "迴龍" })
    }
    func testExternalInterchangeAndOfficialTransferTimeArePreserved() throws {
        let metro = try network()
        let transfer = try XCTUnwrap(metro.transfers.first { $0.from.hasSuffix(":BL08") && $0.to.hasSuffix(":Y17") })
        XCTAssertTrue(transfer.external); XCTAssertEqual(transfer.seconds, 540)
        XCTAssertTrue(metro.transfers.contains { $0.from.hasSuffix(":BL01") && $0.to.hasSuffix(":LB01") })
    }
    func testNightDoesNotRecommendWaitingHoursForClosedMetro() throws {
        let night = ISO8601DateFormatter().date(from: "2026-10-07T19:00:00Z")!
        XCTAssertTrue(try trips("BR19", "BR10", at: night).isEmpty)
    }
    func testSeveralTransfersKeepAllWalksInDuration() throws {
        let result = try trips("R22A", "G03A")
        let first = try XCTUnwrap(result.first)
        XCTAssertGreaterThanOrEqual(first.rides.count, 3)
        XCTAssertEqual(first.walkingDistances.count, first.rides.count + 1)
        XCTAssertEqual(first.transferSeconds.count, first.transfers)
        let value = TripRanking.assessment(first, estimates: .init(), at: noon())
        XCTAssertTrue(value.elapsedSeconds.isFinite)
        XCTAssertGreaterThan(value.walkingSeconds, 210)
    }
    func testTrainProjectionStaysOnTrackStopsAtReportedStationAndExpires() throws {
        let metro = try network(), pattern = try XCTUnwrap(metro.patterns.first { $0.lineID.hasSuffix(":BR") && $0.direction == "0" })
        let station = try XCTUnwrap(metro.station(pattern.stationIDs[5])), date = noon()
        let report = MetroTrainReport(id: "TEST-TRAIN", operatorID: "TRTC", patternID: pattern.id, direction: pattern.direction,
            nextStationID: station.id, destinationStationID: pattern.stationIDs.last!, remainingSeconds: 30, observedAt: date, atPlatform: false)
        let prepared = try XCTUnwrap(PreparedMetroTrain(report: report, network: metro))
        let start = try XCTUnwrap(prepared.pose(at: date)), moving = try XCTUnwrap(prepared.pose(at: date.addingTimeInterval(15)))
        XCTAssertGreaterThan(start.coordinate.distance(to: moving.coordinate), 10)
        XCTAssertLessThan(moving.coordinate.distance(to: station.coordinate), start.coordinate.distance(to: station.coordinate))
        let stopped = try XCTUnwrap(prepared.pose(at: date.addingTimeInterval(45)))
        XCTAssertLessThan(stopped.coordinate.distance(to: pattern.stationCoordinates[5]), 1)
        XCTAssertEqual(stopped.seconds, 0); XCTAssertTrue(stopped.estimatedPosition)
        XCTAssertNil(prepared.pose(at: date.addingTimeInterval(76)))
        let track = RouteLine(coordinates: pattern.coordinates)
        XCTAssertLessThan(try XCTUnwrap(track.match(moving.coordinate, heading: nil)).distance, 1)
    }
    func testOfficialCountdownUsesSourceTimestampAndDoesNotReviveExpiredBusData() throws {
        let metro = try network(), pattern = try XCTUnwrap(metro.patterns.first { $0.lineID.hasSuffix(":BR") && $0.direction == "0" })
        let date = noon(), stamp = ISO8601DateFormatter().string(from: date)
        let arrival: [String:Any] = ["stationID":pattern.stationIDs[1],"patternID":pattern.id,"direction":pattern.direction,
            "destinationStationID":pattern.stationIDs.last!,"seconds":120,"observedAt":stamp]
        let bytes = try JSONSerialization.data(withJSONObject:["schema":1,"source":"Taipei Metro authorized API","trains":[],"arrivals":[arrival]])
        let packet = try MetroRealtime(data: bytes, network: metro, at: date)
        let mixed = packet.applying(to: EstimateFeed(seconds:["bus:stop":800],updatedAt:date.addingTimeInterval(-300)),network:metro,at:date.addingTimeInterval(30))
        let id = "\(pattern.lineID):\(pattern.id):\(pattern.direction):\(pattern.stationIDs[1])"
        XCTAssertNil(mixed.seconds["bus:stop"])
        XCTAssertEqual(mixed.seconds[id],90)
        XCTAssertNil(packet.arrivals[0].remaining(at:date.addingTimeInterval(76)))
        let fake = try JSONSerialization.data(withJSONObject:["schema":1,"source":"schedule simulation","trains":[],"arrivals":[arrival]])
        XCTAssertThrowsError(try MetroRealtime(data:fake,network:metro,at:date))
    }
    func testBusMetroBusJourneyKeepsBothActualTransfers() throws {
        let metro = try network(); var metadata = TransitMetadata(); metro.attach(to:&metadata)
        let a = try XCTUnwrap(metro.stations.first { $0.code == "BR19" }), b = try XCTUnwrap(metro.stations.first { $0.code == "BR10" })
        let origin = Coordinate(latitude:a.coordinate.latitude+0.015,longitude:a.coordinate.longitude)
        // Due south lands almost exactly on BR08, making the last bus an unnecessary
        // detour. Keep this fixture outside rail access so it really requires both feeders.
        let destination = Coordinate(latitude:b.coordinate.latitude-0.015,longitude:b.coordinate.longitude+0.015)
        XCTAssertTrue(metro.stations.allSatisfy { $0.coordinate.distance(to:destination) > 100 })
        for (name,points) in [("feeder-in",[origin,a.coordinate]),("feeder-out",[b.coordinate,destination])] {
            metadata.routes[name] = BusRoute(id:name,parentID:name,name:name,variantName:name,departure:"A",destination:"B")
            for (index,coordinate) in points.enumerated() {
                let id = "\(name):\(index)", stop = BusStop(id:id,routeID:name,stationID:id,name:id,direction:"0",sequence:index,coordinate:coordinate)
                metadata.stops[id] = stop;metadata.stations[id] = Station(id:id,name:id,coordinate:coordinate,address:"",bearing:"",stopIDs:[id])
                metadata.paths[name,default:[]].append(StopReference(stopID:id,sequence:index))
            }
        }
        metadata.rebuildRouteCatalog()
        let result = MultimodalPlanner(metadata:metadata).plan(from:origin,to:destination,maximumWalk:100,limit:12,at:noon())
        let trip = try XCTUnwrap(result.first { $0.rides.map(\.route.mode) == [.bus,.metro,.bus] })
        XCTAssertEqual(trip.walkingDistances.count,4);XCTAssertEqual(trip.transferSeconds.count,2)
        XCTAssertTrue(TripRanking.assessment(trip,estimates:.init(),at:noon()).elapsedSeconds.isFinite)
    }
    func testOneMixedPlannerUsesEachQueryHoursOfficialBusTimes() throws {
        let metro = try network(); var metadata = TransitMetadata(); metro.attach(to:&metadata)
        let a = try XCTUnwrap(metro.stations.first { $0.code == "BR19" }), b = try XCTUnwrap(metro.stations.first { $0.code == "BR10" })
        let origin = Coordinate(latitude:a.coordinate.latitude+0.015,longitude:a.coordinate.longitude)
        let destination = Coordinate(latitude:b.coordinate.latitude-0.015,longitude:b.coordinate.longitude+0.015)
        XCTAssertTrue(metro.stations.allSatisfy { $0.coordinate.distance(to:destination) > 100 })
        for (name,points) in [("feeder-in",[origin,a.coordinate]),("feeder-out",[b.coordinate,destination])] {
            metadata.routes[name] = BusRoute(id:name,parentID:name,name:name,variantName:name,departure:"A",destination:"B")
            for (index,coordinate) in points.enumerated() {
                let id = "\(name):\(index)", stop = BusStop(id:id,routeID:name,stationID:id,name:id,direction:"0",sequence:index,coordinate:coordinate)
                metadata.stops[id] = stop;metadata.stations[id] = Station(id:id,name:id,coordinate:coordinate,address:"",bearing:"",stopIDs:[id])
                metadata.paths[name,default:[]].append(StopReference(stopID:id,sequence:index))
            }
        }
        metadata.rebuildRouteCatalog()
        // 2026-10-08 is a Thursday: 300 s at noon, 900 s in the evening peak.
        let periods: [[String: Any]] = [["weekday":4,"startHour":12,"endHour":13,"seconds":[300]],
                                        ["weekday":4,"startHour":18,"endHour":19,"seconds":[900]]]
        metadata.officialTravelTimes = try OfficialTravelTimes(data: JSONSerialization.data(withJSONObject: ["schema":1,"routes":[
            ["route":"feeder-in","subroute":"feeder-in","direction":"0","updated":"2026-10-05T05:00:00+08:00",
             "edges":[["feeder-in:0","feeder-in:1"]],"periods":periods]]]))
        let planner = MultimodalPlanner(metadata:metadata)
        for (date, seconds) in [(noon(), 300.0), (noon().addingTimeInterval(6 * 3600), 900.0), (noon(), 300.0)] {
            let trip = try XCTUnwrap(planner.plan(from:origin,to:destination,maximumWalk:100,limit:12,at:date)
                .first { $0.rides.map(\.route.mode) == [.bus,.metro,.bus] })
            // Scaled by the hour's measured pace factor, as everywhere (TravelTimeModel).
            XCTAssertEqual(try XCTUnwrap(trip.rideSeconds.first), seconds * ForecastTuning.current.paceFactor(at: date), accuracy: 0.001)
        }
    }
    func testBoardingAnAlternateOperatingPatternRequiresEveryPlannedStationInOrder() throws {
        let metro = try network(); var metadata = TransitMetadata(); metro.attach(to:&metadata)
        let pattern = try XCTUnwrap(metro.patterns.first { $0.id.hasSuffix("BL-1") && $0.direction == "1" })
        let stops = metadata.orderedStops(routeID:pattern.id,direction:"1")
        let route = try XCTUnwrap(metadata.routes[pattern.id])
        let short = TransitRide(route:route,direction:"1",stops:Array(stops[1...3]),coordinates:[])
        let alternate = try XCTUnwrap(metro.patterns.first { $0.id.hasSuffix("BL-2") && $0.direction == "1" })
        XCTAssertTrue(metro.canServe(short,patternID:alternate.id,direction:"1",destinationStationID:alternate.stationIDs.last!))
        let beyond = TransitRide(route:route,direction:"1",stops:Array(stops[1...]),coordinates:[])
        XCTAssertFalse(metro.canServe(beyond,patternID:alternate.id,direction:"1",destinationStationID:alternate.stationIDs.last!))
    }
    /// 國父紀念館 to 南港展覽館: 「請確認走法」 stood beside a line of which every train goes there.
    func testOnlyARideThatSomeTrainsDoNotMakeAsksTheRiderToCheck() throws {
        let metro = try network(); var metadata = TransitMetadata(); metro.attach(to:&metadata)
        func ride(_ line: String, _ from: String, _ to: String) throws -> TransitRide {
            for pattern in metro.patterns where pattern.id.hasSuffix(line) {
                let stops = metadata.orderedStops(routeID:pattern.id,direction:pattern.direction)
                if let a = stops.firstIndex(where: { $0.stationID.hasSuffix(":" + from) }), let b = stops.firstIndex(where: { $0.stationID.hasSuffix(":" + to) }), a < b {
                    return TransitRide(route:try XCTUnwrap(metadata.routes[pattern.id]),direction:pattern.direction,stops:Array(stops[a...b]),coordinates:[])
                }
            }
            throw XCTSkip("No ride from \(from) to \(to)")
        }
        for hour in 0..<18 {
            let date = noon().addingTimeInterval(Double(hour - 6) * 3600)
            XCTAssertFalse(metro.someTrainsMiss(try ride("BL-1","BL17","BL23"),at:date), "\(date)")
            XCTAssertFalse(metro.someTrainsMiss(try ride("O-1","O05","O12"),at:date), "Both branches go as far as 大橋頭")
            XCTAssertFalse(metro.someTrainsMiss(try ride("BR-1","BR10","BR19"),at:date))
        }
        XCTAssertTrue(metro.someTrainsMiss(try ride("O-1","O05","O21"),at:noon()), "Every other train goes to 蘆洲")
        XCTAssertTrue(metro.someTrainsMiss(try ride("O-2","O05","O54"),at:noon()))
    }
    func testPublishedDwellBelongsToOriginStationInBothDirections() throws {
        let metro = try network()
        let a = try XCTUnwrap(metro.patterns.first { $0.id.hasSuffix("BL-1") && $0.direction == "0" })
        let b = try XCTUnwrap(metro.patterns.first { $0.id == a.id && $0.direction == "1" })
        let stop = try XCTUnwrap(a.stationIDs.firstIndex { $0.hasSuffix(":BL22") })
        let back = try XCTUnwrap(b.stationIDs.firstIndex { $0.hasSuffix(":BL22") })
        XCTAssertEqual(a.dwellSeconds[stop],24);XCTAssertEqual(b.dwellSeconds[back],24)
        XCTAssertEqual(metro.ridingSeconds(routeID:a.id,direction:a.direction,from:a.stationIDs[0],to:a.stationIDs[1]),a.seconds[0])
    }
    func testLiveCityCatalogHasUsefulMetroAlternativesWithoutExcessiveSearchTime() throws {
        guard let folder = ProcessInfo.processInfo.environment["BUS_LIVE_FEEDS_DIRECTORY"] else { throw XCTSkip("Live city metadata not requested") }
        var feeds: [String:Data] = [:]
        for name in ["GetRoute","GetStop","GetPathDetail","GetBusShape"] {
            feeds[name] = try Data(contentsOf:URL(fileURLWithPath:folder).appendingPathComponent(name+".json"))
        }
        var metadata = try FeedDecoder.metadata(feeds:feeds); let metro = try network();metro.attach(to:&metadata)
        let began = Date(), planner = MultimodalPlanner(metadata:metadata)
#if !DEBUG
        XCTAssertLessThan(Date().timeIntervalSince(began),10)
#endif
        for (from,to) in [("BR19","BR10"),("R22A","G03A"),("LB12","BR19"),("O54","O21")] {
            let a = try XCTUnwrap(metro.stations.first { $0.code == from }), b = try XCTUnwrap(metro.stations.first { $0.code == to })
            let start = Date(), trips = planner.plan(from:a.coordinate,to:b.coordinate,maximumWalk:800,limit:12,at:noon())
            XCTAssertFalse(trips.isEmpty);XCTAssertTrue(trips.contains { $0.rides.contains { $0.route.mode != .bus } })
            let elapsed = Date().timeIntervalSince(start)
#if !DEBUG
            XCTAssertLessThan(elapsed,10)
#endif
            print("METRO_LIVE_AUDIT",from,to,"seconds",elapsed,"choices",trips.count,"rides",trips.first?.rides.map { $0.route.name } ?? [])
        }
    }
    func testSharedInterchangeExitsAreAvailableOnEveryLineWithoutDuplicatingMapPoints() throws {
        let metro=try network()
        for (emptyCode,ownerCode) in [("G12","BL11"),("O05","G09"),("G10","R08"),("R07","O06")] {
            let station=try XCTUnwrap(metro.stations.first { $0.code==emptyCode })
            let owner=try XCTUnwrap(metro.stations.first { $0.code==ownerCode })
            XCTAssertFalse(owner.exits.isEmpty)
            XCTAssertEqual(Set(metro.station(station.id)!.exits.map(\.id)),Set(owner.exits.map(\.id)))
            XCTAssertNotNil(metro.nearestExit(stationID:station.id,to:station.coordinate))
        }
        XCTAssertEqual(metro.stations.filter { ["TRTC","NTMC"].contains($0.operatorID) }.flatMap(\.exits).count,486,"Physical entrances must not be duplicated on the map")
        var raw=try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(metro)) as? [String:Any])
        var transfers=try XCTUnwrap(raw["transfers"] as? [[String:Any]])
        for i in transfers.indices where transfers[i]["from"] as? String == "metro:TRTC:G12" { transfers[i]["external"]=true }
        raw["transfers"]=transfers
        let disconnected=try MetroNetwork(data:JSONSerialization.data(withJSONObject:raw))
        XCTAssertTrue(try XCTUnwrap(disconnected.station("metro:TRTC:G12")).exits.isEmpty,"Outdoor transfers must not invent shared entrances")
    }
    func testEveryCatalogStationUsesItsOwnOrAnExplicitlySharedEntrance() throws {
        let metro = try network()
        var repaired = 0
        for station in metro.stations {
            let resolved = try XCTUnwrap(metro.station(station.id))
            if !station.exits.isEmpty {
                XCTAssertEqual(Set(resolved.exits.map(\.id)),Set(station.exits.map(\.id)),station.code)
                continue
            }
            let links = metro.transfers.filter { $0.from == station.id && !$0.external }
            let owners = links.compactMap { link in metro.stations.first { $0.id == link.to } }
                .filter { $0.name == station.name && !$0.exits.isEmpty && $0.coordinate.distance(to:station.coordinate) <= 400 }
            if !owners.isEmpty {
                repaired += 1
                XCTAssertFalse(resolved.exits.isEmpty,station.code)
                XCTAssertNotNil(metro.nearestExit(stationID:station.id,to:station.coordinate),station.code)
            }
        }
        XCTAssertGreaterThanOrEqual(repaired,4)
        XCTAssertTrue(Set(["BL","BR","G","O","R","LB","Y"]).isSubset(of:Set(metro.lines.map(\.code))))
        print("ALL_LINE_ENTRANCES lines=\(metro.lines.map(\.code).sorted()) stations=\(metro.stations.count) shared_repairs=\(repaired)")
    }

    func testGongguanXimenCandidateCoverageAudit() throws {
        guard let folder=ProcessInfo.processInfo.environment["BUS_LIVE_FEEDS_DIRECTORY"] else { throw XCTSkip("Explicit bundled city audit") }
        var feeds:[String:Data]=[:]
        for name in ["GetRoute","GetStop","GetPathDetail","GetBusShape"] { feeds[name]=try Data(contentsOf:URL(fileURLWithPath:folder).appendingPathComponent(name+".json")) }
        var metadata=try FeedDecoder.metadata(feeds:feeds)
        let metro=try network();metro.attach(to:&metadata)
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        metadata.officialTravelTimes=try OfficialTravelTimes(data:Data(contentsOf:root.appendingPathComponent("TaipeiBus/OfficialTravelTimes.json"))).matching(metadata)
        let planner=MultimodalPlanner(metadata:metadata)
        let date=try XCTUnwrap(ISO8601DateFormatter().date(from:"2026-10-15T08:25:00Z"))
        let destination=Coordinate(latitude:25.0434,longitude:121.5062)
        for origin in [Coordinate(latitude:25.0192,longitude:121.5390),Coordinate(latitude:25.0192,longitude:121.5410),Coordinate(latitude:25.0180,longitude:121.5380)] {
            let trips=planner.plan(from:origin,to:destination,maximumWalk:1200,limit:36,at:date)
            let ranked=TripRanking.recommended(trips,estimates:.init(),at:date,limit:36,diverse:false)
            let green=ranked.filter { $0.rides.count==1 && $0.rides[0].route.lineCode=="G" }
            print("GONGGUAN_COVERAGE origin=\(origin) candidates=\(trips.count) directGreen=\(green.count)")
            for (index,trip) in ranked.enumerated() where index<10 || green.contains(where: { $0.id==trip.id }) {
                let rating=TripRanking.assessment(trip,estimates:.init(),at:date)
                print("GONGGUAN_CHOICE index=\(index) routes=\(trip.rides.map { $0.route.name }) boarding=\(trip.rides.map { $0.boarding.name }) alighting=\(trip.rides.map { $0.alighting.name }) walk=\(rating.walkingSeconds/60) wait=\(rating.waitingSeconds/60) ride=\(trip.rideSeconds.reduce(0,+)/60) total=\(rating.elapsedSeconds/60)")
            }
            XCTAssertFalse(green.isEmpty,"A direct Gongguan-Ximen train must be retained in the city catalog")
        }
    }

    #if canImport(MapKit)
    @MainActor
    func testGongguanXimenWalkingEndpointsAudit() async throws {
        guard ProcessInfo.processInfo.environment["BUS_LIVE_FEEDS_DIRECTORY"] != nil else { throw XCTSkip("Explicit walking audit") }
        let metro=try network(), origin=Coordinate(latitude:25.0192,longitude:121.5390), destination=Coordinate(latitude:25.0434,longitude:121.5062)
        let gongguan=try XCTUnwrap(metro.stations.first { $0.code=="G07" }), ximen=try XCTUnwrap(metro.stations.first { $0.code=="G12" })
        let entry=try XCTUnwrap(metro.nearestExit(stationID:gongguan.id,to:origin)), exit=try XCTUnwrap(metro.nearestExit(stationID:ximen.id,to:destination))
        for (name,from,to) in [(entry.name,origin,entry.coordinate),(exit.name,exit.coordinate,destination),("legacy station centre",ximen.coordinate,destination)] {
            let request=MKDirections.Request();request.transportType = .walking
            request.source=MKMapItem(placemark:MKPlacemark(coordinate:CLLocationCoordinate2D(latitude:from.latitude,longitude:from.longitude)))
            request.destination=MKMapItem(placemark:MKPlacemark(coordinate:CLLocationCoordinate2D(latitude:to.latitude,longitude:to.longitude)))
            let response=try await MKDirections(request:request).calculate()
            for route in response.routes {
                let points=(0..<route.polyline.pointCount).map { i in let c=route.polyline.points()[i].coordinate;return Coordinate(latitude:c.latitude,longitude:c.longitude) }
                print("GONGGUAN_WALK exit=\(name) from=\(from) to=\(to) seconds=\(route.expectedTravelTime) meters=\(route.distance) startGap=\(points.first.map { $0.distance(to:from) } ?? -1) endGap=\(points.last.map { $0.distance(to:to) } ?? -1) type=\(route.transportType.rawValue)")
                if name != "legacy station centre" { XCTAssertNotNil(AnchoredPedestrianPath.make(points,from:from,to:to),"Official metro entrance must remain walkable") }
            }
            XCTAssertFalse(response.routes.isEmpty)
        }
    }
    #endif

    func testEveryOfficialStationHasAUsableTrainTrackIncludingOffsetStationCentres() throws {
        let metro = try network(), date = noon()
        for pattern in metro.patterns {
            for index in pattern.stationIDs.indices {
                let report = MetroTrainReport(id:"TRACK-TEST",operatorID:"TRTC",patternID:pattern.id,direction:pattern.direction,
                    nextStationID:pattern.stationIDs[index],destinationStationID:pattern.stationIDs.last!,remainingSeconds:0,observedAt:date,atPlatform:true)
                let prepared = try XCTUnwrap(PreparedMetroTrain(report:report,network:metro),pattern.id+" "+pattern.stationIDs[index])
                let pose = try XCTUnwrap(prepared.pose(at:date))
                XCTAssertLessThan(pose.coordinate.distance(to:pattern.stationCoordinates[index]),1)
            }
        }
    }
}

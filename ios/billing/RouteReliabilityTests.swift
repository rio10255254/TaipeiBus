import XCTest
import MapKit
import UserNotifications
@testable import TransitCore
@testable import TaipeiBus

/// The production entry point, full bundled network and real street provider. No
/// preverified options or fabricated pedestrian geometry may make this test pass.
@MainActor final class RouteReliabilityTests: XCTestCase {
    let campus = Coordinate(latitude: 25.01945, longitude: 121.53955)

    func testOneReminderIsKeptUntilItsTimeOrTheTripBegins() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName:"departure-reminder-test")); defaults.removePersistentDomain(forName:"departure-reminder-test")
        var added: [UNNotificationRequest] = [], removed = 0, allowed = false
        let notices = DepartureReminders.Notices(allowed:{ allowed }, add:{ added.append($0) }, remove:{ _ in removed += 1 })
        let now = Date(), place = TravelPlace(name:"內湖站",address:"",coordinate:campus)
        func reminder(_ id: String, hours: Double) -> DepartureReminder {
            let leave = now.addingTimeInterval(hours * 3_600)
            return DepartureReminder(optionID:id,destination:place,origin:nil,leave:leave,fires:DepartureNotice.fires(leave:leave,now:now)!,arrival:nil,line:"630")
        }
        let store = DepartureReminders(defaults:defaults,notices:notices,now:now)
        let refused = await store.set(reminder("a",hours:2),now:now)
        XCTAssertFalse(refused,"Nothing is promised while iOS keeps notifications off"); XCTAssertNil(store.current); XCTAssertTrue(added.isEmpty)
        allowed = true
        for id in ["a","b"] { let set = await store.set(reminder(id,hours:2),now:now); XCTAssertTrue(set) }
        XCTAssertEqual(store.current?.optionID,"b","The newer one takes the place of the older"); XCTAssertEqual(Set(added.map(\.identifier)).count,1)
        let trigger = try XCTUnwrap(added.last?.trigger as? UNTimeIntervalNotificationTrigger)
        XCTAssertEqual(trigger.timeInterval,2 * 3_600 - DepartureNotice.lead,accuracy:1)
        XCTAssertTrue(added.last?.content.title.contains("10") == true); XCTAssertTrue(added.last?.content.body.contains("630") == true)
        XCTAssertTrue(store.current?.isFor("b",leaving:now.addingTimeInterval(2 * 3_600 + 240)) == true,"Live times move it by minutes")
        // Another launch of the app still has it; an hour after its time it is gone, and so it is once the rider set out.
        XCTAssertEqual(DepartureReminders(defaults:defaults,notices:notices,now:now.addingTimeInterval(7_500)).current,store.current)
        XCTAssertNil(DepartureReminders(defaults:defaults,notices:notices,now:now.addingTimeInterval(3 * 3_600 + 5)).current)
        store.departed(to:TravelPlace(name:"別處",address:"",coordinate:campus)); XCTAssertNotNil(store.current)
        store.departed(to:place); XCTAssertNil(store.current); XCTAssertNil(defaults.data(forKey:"departureReminder")); XCTAssertGreaterThan(removed,2)
    }

    func testTemporaryStreetFailureDoesNotEnterUnreachableCache() async throws {
        let p = JourneyPlannerModel(); defer { p.finish() }
        let leg = WalkingLeg(from:campus,to:.init(latitude:25.026154,longitude:121.543636))
        var calls = 0
        p.testStreet = { value,_ in
            calls += 1
            if calls == 1 { throw NSError(domain:MKErrorDomain,code:Int(MKError.Code.serverFailure.rawValue)) }
            var checked = value; checked.distance = 1200; checked.duration = 900
            checked.coordinates = [value.from,value.to]; return checked
        }
        let failed = try await p.auditStreet(leg)
        XCTAssertFalse(failed.verified); XCTAssertTrue(failed.temporaryStreetFailure)
        let recovered = try await p.auditStreet(leg)
        XCTAssertTrue(recovered.verified); XCTAssertEqual(calls,2)
    }

    func testInterruptedBikeAccessDoesNotDownloadTheRideAndEgress() async throws {
        let p = JourneyPlannerModel(); defer { p.finish() }
        let pickup = BikeStation(id:"p",name:"pickup",coordinate:.init(latitude:25.0195,longitude:121.54),capacity:30)
        let dropoff = BikeStation(id:"d",name:"dropoff",coordinate:.init(latitude:25.026,longitude:121.543),capacity:30)
        let end = Coordinate(latitude:25.026154,longitude:121.543636)
        var leg = WalkingLeg(from:campus,to:end)
        leg.bike = BikeLeg(BikeConnection(pickup:pickup,dropoff:dropoff,bikes:8,docks:8,
            accessMeters:100,rideMeters:900,egressMeters:100,accessSeconds:80,
            rideSeconds:300,egressSeconds:80,handlingSeconds:60))
        var calls = 0
        p.testStreet = { _,_ in
            calls += 1
            throw NSError(domain:MKErrorDomain,code:Int(MKError.Code.serverFailure.rawValue))
        }
        let failed = try await p.verifyCyclingLegForTest(leg)
        XCTAssertFalse(failed.verified); XCTAssertTrue(failed.temporaryStreetFailure)
        XCTAssertEqual(calls,1,"No cycling or onward request is useful until the pickup walk is confirmed")
    }

    func testProductionSearchRetriesAfterAnInitialProviderInterruption() async throws {
        let service = TransitService(), p = JourneyPlannerModel(); defer { p.finish() }
        let loaded = await service.offlineMetroMetadata(), metadata = try XCTUnwrap(loaded)
        var failedAt: Date?, failures = 0
        p.testStreet = { value,_ in
            let now = Date(); if failedAt == nil { failedAt = now }
            if now.timeIntervalSince(failedAt!) < 1.5 {
                failures += 1
                throw NSError(domain:MKErrorDomain,code:Int(MKError.Code.unknown.rawValue))
            }
            var checked = value
            checked.distance = value.from.distance(to:value.to)*1.2
            checked.duration = (checked.distance ?? 0)/1.25
            checked.coordinates = [value.from,value.to]; return checked
        }
        p.setDestination(TravelPlace(name:"內湖站",address:"",coordinate:.init(latitude:25.083675,longitude:121.594363)),
            metadata:metadata,currentLocation:campus)
        for _ in 0..<1200 {
            if !p.planning && !p.checkingWalks { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        XCTAssertGreaterThan(failures,0)
        XCTAssertLessThanOrEqual(failures,2,"A shared provider interruption must stop the batch instead of querying every platform")
        XCTAssertTrue(p.options.contains { $0.verified && $0.walkIssue == nil })
        XCTAssertNil(p.message,"A temporary first pass must recover within the same search")
    }

    /// Every stop lies farther than one would like to walk: the trains are still offered, not only a taxi.
    func testTheOnlyTransitThereIsKeepsItsLongWalk() async throws {
        let service = TransitService(), loaded = await service.offlineMetroMetadata(), metadata = try XCTUnwrap(loaded)
        for (walk, offered) in [(2_400.0, true), (4_500.0, false)] {
            let p = JourneyPlannerModel(); defer { p.finish() }
            p.testStreet = { value,_ in
                var checked = value; checked.distance = max(walk, value.from.distance(to:value.to)*1.2)
                checked.duration = checked.distance!/1.25; checked.coordinates = [value.from,value.to]; return checked
            }
            p.setDestination(TravelPlace(name:"內湖站",address:"",coordinate:.init(latitude:25.083675,longitude:121.594363)),metadata:metadata,currentLocation:campus)
            for _ in 0..<1200 {
                if !p.planning && !p.checkingWalks { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            let transit = p.options.filter { $0.trip != nil && !$0.hailed && !$0.cycles }
            XCTAssertEqual(!transit.isEmpty,offered,"\(walk) m: \(p.options.map(\.id))")
            XCTAssertTrue(transit.allSatisfy { $0.walksFar && $0.walkIssue == nil && p.canUse($0) })
        }
    }

    func testZhihongIndoorFixRetainsTheProviderWalkingRoute() async throws {
        let p = JourneyPlannerModel(); p.auditStreetDiagnostics = true
        defer { p.finish() }
        let from = Coordinate(latitude:25.0189833,longitude:121.5396361)
        let entrance = Coordinate(latitude:25.026154,longitude:121.543636)
        let leg = try await p.auditStreet(WalkingLeg(from:from,to:entrance))
        XCTAssertTrue(leg.verified,"The provider has a real walking route; an ordinary building-access offset must not delete it")
    }
    func testComparisonRecoversEvenWhenAnEarlyCheckedRouteRemainsUsable() async throws {
        let service = TransitService(), p = JourneyPlannerModel(); defer { p.finish() }
        let loaded = await service.offlineMetroMetadata(), metadata = try XCTUnwrap(loaded)
        var calls = 0, successes = 0, failures = 0, failedAt: Date?
        p.testStreet = { value, _ in
            calls += 1
            if calls >= 3, failedAt == nil { failedAt = Date() }
            if let failedAt, Date().timeIntervalSince(failedAt) < 1.5 {
                failures += 1
                throw NSError(domain:MKErrorDomain,code:Int(MKError.Code.serverFailure.rawValue))
            }
            successes += 1
            var result = value
            result.distance = value.from.distance(to:value.to)*1.2
            result.duration = (result.distance ?? 0)/1.25
            result.coordinates = [value.from,value.to]; return result
        }
        p.setDestination(TravelPlace(name:"內湖站",address:"",coordinate:.init(latitude:25.083675,longitude:121.594363)),
            metadata:metadata,currentLocation:campus)
        for _ in 0..<1200 {
            if !p.planning, !p.checkingWalks { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        XCTAssertGreaterThan(failures,0)
        XCTAssertGreaterThanOrEqual(successes,4,"The temporary outage must not freeze the first usable route as the only recommendation")
        XCTAssertTrue(p.options.contains { $0.verified && $0.rides.contains { $0.route.mode != .bus } })
        XCTAssertNil(p.message)
    }

    func testZhihongToBothReportedDestinationsThroughProductionPlanner() async throws {
        let from = Coordinate(latitude:25.0189833,longitude:121.5396361)
        try await verifyOtherJourney(from:from,to:.init(latitude:25.083675,longitude:121.594363),name:"Zhihong_Neihu",requireRail:true)
        // Published shop pin for 牛肆, 吉林路422號. Street planning must not
        // depend on a separate live POI-name search returning the shop today.
        try await verifyOtherJourney(from:from,to:.init(latitude:25.0660056,longitude:121.5302137),name:"Zhihong_NiuSi")
    }

    func testRepeatedProductionSearchWithMovingOriginAndCancelledComparisons() async throws {
        let service = TransitService(), p = JourneyPlannerModel()
        defer { p.finish() }
        let loaded = await service.offlineMetroMetadata(), metadata = try XCTUnwrap(loaded)
        let bikes = await service.bikeNetwork(), counts = await service.bikeAvailability(network:bikes)
        p.updateBikes(network:bikes,availability:counts)
        p.updateSnapshot(await service.refresh()); p.auditStreetDiagnostics = true
        let neihu = try XCTUnwrap(metadata.metro.stations.first { $0.code == "BR19" })
        let targets = [neihu.coordinate, Coordinate(latitude:25.0660056,longitude:121.5302137)]
        let origins = [campus, Coordinate(latitude:25.01967,longitude:121.53943),
            Coordinate(latitude:25.0202,longitude:121.5397), Coordinate(latitude:25.0185,longitude:121.5385),
            Coordinate(latitude:25.0189833,longitude:121.5396361), Coordinate(latitude:25.0189833,longitude:121.5394361)]
        for index in 0..<12 {
            let start = Date(), from = origins[index % origins.count], to = targets[index % targets.count]
            // Changing origin starts work for the old target; selecting the next
            // target immediately cancels it, just as two consecutive user edits do.
            p.useLocation(from,metadata:metadata)
            p.setDestination(TravelPlace(name:"Repeat-\(index)",address:"",coordinate:to),metadata:metadata,currentLocation:from)
            for _ in 0..<1200 {
                if p.options.contains(where: { $0.verified && $0.walkIssue == nil }) { break }
                if !p.planning && !p.checkingWalks { break }
                try await Task.sleep(for:.milliseconds(100))
            }
            let checked = p.options.filter { $0.verified && $0.walkIssue == nil }
            print("REPEATED_PLAN index=\(index) from=\(from) to=\(to) seconds=\(Date().timeIntervalSince(start)) checked=\(checked.count) planning=\(p.planning) checking=\(p.checkingWalks) message=\(p.message ?? "nil")")
            XCTAssertFalse(checked.isEmpty,"Repeated search \(index) must retain an actual verified street connection")
            if checked.isEmpty { break }
        }
    }

    private func verifyOtherJourney(from: Coordinate, to: Coordinate, name: String, requireRail: Bool = false) async throws {
        let service = TransitService(), p = JourneyPlannerModel()
        defer { p.finish() }
        let loaded = await service.offlineMetroMetadata(), metadata = try XCTUnwrap(loaded)
        let bikes = await service.bikeNetwork(), counts = await service.bikeAvailability(network:bikes)
        let snapshot = await service.refresh()
        p.auditStreetDiagnostics = true
        p.updateBikes(network:bikes,availability:counts); p.updateSnapshot(snapshot)
        p.setDestination(TravelPlace(name:name,address:"",coordinate:to),metadata:metadata,currentLocation:from)
        for _ in 0..<1500 {
            if !p.planning, !p.checkingWalks { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        let checked = p.options.filter { $0.verified && $0.walkIssue == nil }
        print("GENERAL_JOURNEY name=\(name) checked=\(checked.count) message=\(p.message ?? "nil")")
        for option in checked {
            print("GENERAL_OPTION name=\(name) modes=\(option.rides.map { $0.route.mode.rawValue }) routes=\(option.rides.map { $0.route.name }) bikes=\(option.walks.filter { $0.bike != nil }.count) total=\(p.duration(option,at:Date())?.totalSeconds ?? -1)")
        }
        XCTAssertFalse(checked.isEmpty,"\(name) must work through the same production planner")
        XCTAssertTrue(checked.contains { !$0.rides.isEmpty },"These cross-city journeys must retain a checked transit option")
        if requireRail {
            XCTAssertTrue(checked.contains { option in
                option.rides.contains { $0.route.mode != .bus } &&
                    (p.duration(option,at:Date())?.totalSeconds ?? .infinity) < 3_900
            },"A quick provisional bus cannot crowd out a reasonable checked MRT alternative")
        }
        XCTAssertNil(p.message)
    }
    func testNeihuToNTUUsesTheSameProductionFlowInReverse() async throws {
        try await verifyOtherJourney(from:.init(latitude:25.083675,longitude:121.594363),to:campus,name:"Neihu_NTU",requireRail:true)
    }
    func testNTUToXimenUsesTheSameProductionFlowAcrossDifferentLines() async throws {
        try await verifyOtherJourney(from:campus,to:.init(latitude:25.0434,longitude:121.5062),name:"NTU_Ximen")
    }
    func testCityHallToMiramarUsesTheSameProductionFlowForALandmark() async throws {
        try await verifyOtherJourney(from:.init(latitude:25.041171,longitude:121.565227),
            to:.init(latitude:25.0835,longitude:121.5584),name:"CityHall_Miramar")
    }

    func testCampusToNeihuProductionPlanningWithCurrentSupply() async throws {
        let service = TransitService()
        let loaded = await service.offlineMetroMetadata()
        let metadata = try XCTUnwrap(loaded)
        let station = try XCTUnwrap(metadata.metro.stations.first { $0.code == "BR19" })
        let bikes = await service.bikeNetwork()
        let counts = await service.bikeAvailability(network: bikes)
        let snapshot = await service.refresh()
        print("LIVE_FEEDS gps_age=\(snapshot.sourceUpdatedAt.map { Date().timeIntervalSince($0) } ?? -1) eta_age=\(snapshot.estimates.updatedAt.map { Date().timeIntervalSince($0) } ?? -1) vehicles=\(snapshot.vehicles.count) gps_error=\(snapshot.vehicleError ?? "nil") eta_error=\(snapshot.estimates.error ?? "nil") bikes=\(counts?.docks.count ?? 0)")
        let p = JourneyPlannerModel()
        p.auditStreetDiagnostics = true
        p.updateBikes(network: bikes, availability: counts)
        p.updateSnapshot(snapshot)
        let started = Date()
        p.setDestination(TravelPlace(name: "內湖站", address: "", coordinate: station.coordinate),
                         metadata: metadata, currentLocation: campus)
        var first: Double?
        for _ in 0..<1200 {
            if first == nil, p.options.contains(where: { $0.verified && $0.walkIssue == nil }) {
                first = Date().timeIntervalSince(started)
                print("FIRST_CHECKED seconds=\(first!) options=\(p.options.count)")
            }
            if !p.planning, !p.checkingWalks { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("CAMPUS_NEIHU elapsed=\(Date().timeIntervalSince(started)) planning=\(p.planning) checking=\(p.checkingWalks) message=\(p.message ?? "nil") options=\(p.options.count)")
        for option in p.options {
            print("CHECKED_OPTION id=\(option.id) verified=\(option.verified) issue=\(option.walkIssue ?? "nil") walks=\(option.walks.map { $0.distance ?? -1 }) total=\(p.duration(option, at: Date())?.totalSeconds ?? -1)")
        }
        XCTAssertNotNil(first, "An ordinary campus-to-station journey must not end with every choice removed")
        XCTAssertFalse(p.options.isEmpty)
        XCTAssertTrue(p.options.contains { $0.verified && $0.walkIssue == nil })
        p.finish()
    }

    func testCampusStreetAnchorsAndNeihuStationCentre() async throws {
        let service = TransitService(), p = JourneyPlannerModel()
        let loaded = await service.offlineMetroMetadata(), metadata = try XCTUnwrap(loaded)
        let neihu = try XCTUnwrap(metadata.metro.stations.first { $0.code == "BR19" })
        let technology = try XCTUnwrap(metadata.metro.stations.first { $0.code == "BR08" })
        let entrance = try XCTUnwrap(metadata.metro.nearestExit(stationID: technology.id, to: campus))
        let neihuExit = try XCTUnwrap(metadata.metro.nearestExit(stationID: neihu.id, to: neihu.coordinate))
        p.auditStreetDiagnostics = true
        for (from, to) in [(campus, entrance.coordinate),
                            (Coordinate(latitude:25.01965, longitude:121.53965), entrance.coordinate),
                            (neihuExit.coordinate, neihu.coordinate)] {
            let leg = try await p.auditStreet(WalkingLeg(from: from, to: to))
            print("ANCHOR_CHECK from=\(from) to=\(to) verified=\(leg.verified) meters=\(leg.distance ?? -1)")
        }
        p.finish()
    }
}

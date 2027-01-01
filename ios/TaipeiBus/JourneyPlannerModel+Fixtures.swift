import SwiftUI
import MapKit
import TransitCore

// Trips for the screenshots and the native tests; none of this is in a released app.
extension JourneyPlannerModel {
#if DEBUG
    func auditAgeStreetCache(_ seconds: Double) {
        walkingCache = walkingCache.mapValues { ($0.leg,$0.date.addingTimeInterval(-seconds)) }
    }
    func auditRefineStations() async { await refineLeadingStations(token: generation) }
    func auditRefineEntrances() async { await refineLeadingEntrances(token: generation) }
    func auditMetadata(_ metadata: TransitMetadata) { lastMetadata = metadata }
    func auditStreet(_ leg: WalkingLeg, cycling: Bool = false) async throws -> WalkingLeg {
        try await walk(leg, transport: cycling ? .cycling : .walking)
    }
    func auditVerifyConnections(_ choices: [JourneyOption]) async {
        connectionBases = Dictionary(uniqueKeysWithValues: choices.map { ($0.id, $0) })
        checkingWalks = true
        let token = generation
        await verifyConnections(choices, token: token)
        guard token == generation, !Task.isCancelled else { return }
        checkingWalks = false; publishRecommendations()
    }
    func auditVerifyAdditionalCorridors(_ choices: [JourneyOption]) async {
        for choice in choices where connectionBases[choice.id] == nil { connectionBases[choice.id] = choice }
        checkingWalks = true
        let token = generation
        await verifyConnections([], limit: 24, token: token)
        guard token == generation, !Task.isCancelled else { return }
        checkingWalks = false; publishRecommendations()
    }
    func verifyCyclingLegForTest(_ leg: WalkingLeg) async throws -> WalkingLeg { try await cycle(leg, compareStations: false) }
    /// Controlled inputs; tests still exercise production ranking and navigation methods.
    func auditLoadChoices(_ choices: [JourneyOption], from start: TravelPlace, to end: TravelPlace) {
        cancelRequests(); origin = start; destination = end; usingLocation = false
        started = false; stepIndex = 0; selectionConfirmed = false
        verifiedPool = choices; options = choices
        connectionBases = Dictionary(uniqueKeysWithValues: choices.filter { !$0.cycles }.map { ($0.id, $0) })
        publishRecommendations()
    }
    func auditEnrich(_ option: JourneyOption, metadata: TransitMetadata) async throws -> JourneyOption {
        lastMetadata = metadata
        return try await enrich(option)
    }
    func auditBikeConnections(_ choices: [JourneyOption], at date: Date = Date()) -> [JourneyOption] {
        bikeConnections(for: choices, at: date)
    }
    func auditBikeGatewayProbes(metadata: TransitMetadata, from: Coordinate, to: Coordinate) -> [(Coordinate, Coordinate)] {
        lastMetadata = metadata
        origin = TravelPlace(name:"出發",address:"",coordinate:from)
        destination = TravelPlace(name:"目的地",address:"",coordinate:to)
        return bikeGatewayProbes(at: Date())
    }
    /// A late verification result arriving after Go, without the generation guard of a search.
    func auditLoadAdditionalChoicesWhileNavigating(_ choices: [JourneyOption]) {
        verifiedPool.append(contentsOf: choices); publishRecommendations()
    }
    func auditVerifyAdditionalChoices(_ choices: [JourneyOption], delay: Double = 0.15) {
        checkingWalks = true
        let token = generation
        task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, token == self.generation, !Task.isCancelled else { return }
            self.verifiedPool.append(contentsOf: choices)
            self.checkingWalks = false
            self.publishRecommendations()
        }
    }

    /// Deterministic UI scenarios use actual planner routes and explicitly simulated walking.
    func prepareRouteChoicesPreview(_ trips: [TransitTrip], from start: TravelPlace, to end: TravelPlace) {
        cancelRequests(); origin = start; destination = end; usingLocation = false
        started = false; stepIndex = 0; selectionConfirmed = true
        options = trips.map { trip in
            var walks: [WalkingLeg] = []
            for index in 0...trip.rides.count {
                let from = index == 0 ? start.coordinate : trip.rides[index - 1].alighting.coordinate
                let to = index == trip.rides.count ? end.coordinate : trip.rides[index].boarding.coordinate
                let distance = trip.walkingDistances[index], duration = trip.planningWalkSeconds[index]
                var leg = WalkingLeg(from:from,to:to,coordinates:[from,to],distance:distance,duration:duration)
                leg.road = RouteLine(coordinates:leg.coordinates); walks.append(leg)
            }
            return JourneyOption(id:trip.id,trip:trip,walks:walks)
        }
        selectedID = options.first?.id; optionLabels = [:]; message = nil; mapRevision += 1
    }

    /// A taxi to the first metro and one all the way, beside the routes above, on simulated roads.
    func addTaxiPreview() {
        guard let start = origin?.coordinate, let end = destination?.coordinate, let rail = options.first(where: { $0.rides.first?.route.mode.isMetro == true }) else { return }
        func drive(_ from: Coordinate, _ to: Coordinate, distance: Double, seconds: Double) -> WalkingLeg {
            var leg = WalkingLeg(from: from, to: to, coordinates: [from, to], distance: distance, duration: seconds + TaxiRide.hailSeconds)
            leg.drives = true; leg.hailSeconds = TaxiRide.hailSeconds; leg.streetDuration = seconds; leg.road = RouteLine(coordinates: leg.coordinates)
            return leg
        }
        var trip = rail.trip!.asVariant("taxi-access"); trip.drives = [0]
        var walks = rail.walks; walks[0] = drive(start, walks[0].to, distance: 2_400, seconds: 420)
        let whole = drive(start, end, distance: start.distance(to: end) * 1.35, seconds: start.distance(to: end) * 1.35 / 6)
        options += [JourneyOption(id: trip.id, trip: trip, walks: walks), JourneyOption(id: "taxi", trip: nil, walks: [whole])]
        optionLabels = labels(for: options, recommendedOption: options.first, at: Date())
        mapRevision += 1
    }

    /// Deterministic cycling scenario: real stations and a real trip, with simulated street
    /// geometry, so the cycling interface can be checked without Apple's routing. Availability
    /// must already be injected with `updateBikes`.
    func prepareCyclingPreview(trip: TransitTrip?, from start: TravelPlace, to end: TravelPlace, bothEnds: Bool = false) {
        cancelRequests(); origin = start; destination = end; usingLocation = false
        started = false; stepIndex = 0; selectionConfirmed = true
        func cycling(_ connection: BikeConnection, from: Coordinate, to: Coordinate) -> WalkingLeg {
            var bike = BikeLeg(connection)
            bike.toPickup = [from, connection.pickup.coordinate]
            bike.ride = [connection.pickup.coordinate, connection.dropoff.coordinate]
            bike.fromDropoff = [connection.dropoff.coordinate, to]
            var leg = WalkingLeg(from: from, to: to, coordinates: bike.coordinates,
                                 distance: bike.totalMeters, duration: bike.totalSeconds)
            leg.road = RouteLine(coordinates: leg.coordinates)
            leg.streetDuration = bike.totalSeconds
            leg.bike = bike
            return leg
        }
        func walking(_ from: Coordinate, _ to: Coordinate) -> WalkingLeg {
            let meters = from.distance(to: to)
            var leg = WalkingLeg(from: from, to: to, coordinates: [from, to], distance: meters,
                                 duration: BikeRouting.walkingSeconds(meters))
            leg.road = RouteLine(coordinates: leg.coordinates)
            leg.streetDuration = leg.duration
            return leg
        }
        var result: [JourneyOption] = []
        if let whole = BikeRouting.connection(from: start.coordinate, to: end.coordinate, network: bikeNetwork,
                                              availability: bikeAvailability, preferences: preferences) {
            result.append(JourneyOption(id: "youbike", trip: nil,
                walks: [cycling(whole, from: start.coordinate, to: end.coordinate)]))
        }
        if let trip, let first = trip.rides.first, let last = trip.rides.last,
           let access = BikeRouting.connection(from: start.coordinate, to: first.boarding.coordinate,
                                               network: bikeNetwork, availability: bikeAvailability, preferences: preferences) {
            let variant = trip.asVariant("youbike-access")
            var walks = [cycling(access, from: start.coordinate, to: first.boarding.coordinate)]
            for index in trip.rides.indices.dropFirst() {
                walks.append(walking(trip.rides[index - 1].alighting.coordinate, trip.rides[index].boarding.coordinate))
            }
            walks.append(walking(last.alighting.coordinate, end.coordinate))
            result.append(JourneyOption(id: variant.id, trip: variant, walks: walks))
            if bothEnds, let egress = BikeRouting.connection(from: last.alighting.coordinate, to: end.coordinate,
                network: bikeNetwork, availability: bikeAvailability, preferences: preferences) {
                let combined = trip.asVariant("youbike-legs-0-\(walks.count - 1)")
                walks[walks.count - 1] = cycling(egress, from: last.alighting.coordinate, to: end.coordinate)
                result.insert(JourneyOption(id:combined.id,trip:combined,walks:walks),at:0)
            }
        }
        guard !result.isEmpty else { return }
        options = result; verifiedPool = result
        selectedID = result.first?.id
        optionLabels = Dictionary(uniqueKeysWithValues: result.map { ($0.id, $0.bikeOnly ? "騎 YouBike" : "YouBike 接駁") })
        message = nil; mapRevision += 1
    }

    /// A walk with two known corners: north 200 m, right for 300 m, left for 200 m.
    private func prepareTurnsPreview(from start: Coordinate) {
        func place(_ east: Double, _ north: Double) -> Coordinate {
            Coordinate(latitude: start.latitude + north / 111_320, longitude: start.longitude + east / (111_320 * cos(start.latitude * .pi / 180)))
        }
        let path = [start, place(0, 200), place(300, 200), place(300, 400)]
        var leg = WalkingLeg(from: start, to: path[3], coordinates: path, distance: 700, duration: 600)
        let road = RouteLine(coordinates: path)
        leg.road = road; leg.streetDuration = 600
        leg.turns = WalkingTurn.make([("右轉到長春路", path[1]), ("左轉到建國北路二段", path[2]), ("目的地在你的左側", path[3])], on: road)
        origin = TravelPlace(name: "目前位置", address: "", coordinate: start)
        destination = TravelPlace(name: "牛肉火鍋", address: "", coordinate: path[3], englishName: "Beef Hot Pot")
        let option = JourneyOption(id: "turns-interface-check", trip: nil, walks: [leg])
        options = [option]; selectedID = option.id; started = true; stepIndex = 0; mapRevision += 1
    }
    func prepareWalkingPreview() async {
        cancelRequests(); usingLocation = true
        let start = Coordinate.taipei, end = Coordinate(latitude: 25.0410, longitude: 121.5663)
        if ProcessInfo.processInfo.arguments.contains("--test-turns") { return prepareTurnsPreview(from: start) }
        origin = TravelPlace(name: "目前位置", address: "", coordinate: start)
        destination = TravelPlace(name: "市政府附近", address: "", coordinate: end, englishName: "Near City Hall")
        do {
            let leg = try await walk(WalkingLeg(from: start, to: end))
            guard leg.verified else { return }
            let option = JourneyOption(id: "walking-interface-check", trip: nil, walks: [leg])
            options = [option]; selectedID = option.id; started = true; stepIndex = 0; mapRevision += 1
        } catch { return }
    }

    func prepareBoardingPreview(_ trip: TransitTrip, started: Bool = true) {
        cancelRequests()
        guard let first = trip.rides.first, let last = trip.rides.last else { return }
        origin = TravelPlace(name: first.boarding.name, address: "", coordinate: first.boarding.coordinate, englishName: first.boarding.englishName)
        destination = TravelPlace(name: last.alighting.name, address: "", coordinate: last.alighting.coordinate, englishName: last.alighting.englishName)
        usingLocation = false; self.started = started; stepIndex = 0
        var walks = [WalkingLeg(from: first.boarding.coordinate, to: first.boarding.coordinate, distance: 0, duration: 0)]
        for index in trip.rides.indices.dropFirst() {
            let from = trip.rides[index - 1].alighting.coordinate, to = trip.rides[index].boarding.coordinate
            let distance = from.distance(to: to)
            walks.append(WalkingLeg(from: from, to: to, distance: distance, duration: distance / 1.2))
        }
        walks.append(WalkingLeg(from: last.alighting.coordinate, to: last.alighting.coordinate, distance: 0, duration: 0))
        if ProcessInfo.processInfo.arguments.contains("--preview-access-walk") {
            let board = first.boarding.coordinate
            let start = Coordinate(latitude:board.latitude-0.003,longitude:board.longitude)
            walks[0] = WalkingLeg(from:start,to:board,coordinates:[start,board],distance:start.distance(to:board),duration:300)
            origin = TravelPlace(name:"目前位置",address:"",coordinate:start,englishName:"Current location")
        }
        options = [JourneyOption(id: trip.id, trip: trip, walks: walks)]
        selectedID = trip.id; message = nil; mapRevision += 1
    }
#endif
}

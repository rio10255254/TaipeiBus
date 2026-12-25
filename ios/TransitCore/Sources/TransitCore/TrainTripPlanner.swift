import Foundation

extension TransitMetadata {
    /// The street entrances of a metro, TRA or high-speed station.
    public func exits(stationID: String) -> [MetroExit] { metro.station(stationID)?.exits ?? rail.station(stationID)?.exits ?? [] }
    public func nearestExit(stationID: String, to point: Coordinate) -> MetroExit? {
        if let exit = metro.nearestExit(stationID: stationID, to: point) { return exit }
        return rail.station(stationID)?.exits.min { $0.coordinate.distance(to: point) < $1.coordinate.distance(to: point) }
    }
}

extension TransitTrip {
    /// Where the timetabled trains of the trip are.
    public var trainIndexes: [Int] { rides.indices.filter { rides[$0].train != nil } }
    /// The trains as one choice: 高鐵, 對號快車 or 區間車. Nil without a train.
    public var trainFamily: String? {
        let kinds = rides.compactMap { $0.train?.kind }
        return kinds.isEmpty ? nil : kinds.contains(.hsr) ? "hsr" : kinds.allSatisfy(\.isLocal) ? "local" : "express"
    }
}

/// Door to door by TRA and high-speed rail: the city's own planner takes the rider to the station and on from
/// it, the timetable carries them between. Stations are tried with a quick guess of the way there first; only
/// the ones a good train actually uses get a real route, and the trains are then chosen again with the real
/// times, until nothing changes. A guess never decides a trip.
public struct TrainTripPlanner: Sendable {
    /// The city planner: trips from, to, leaving at; `now` when it leaves right away and may use live arrivals.
    /// Called from several threads at once.
    public typealias City = @Sendable (_ from: Coordinate, _ to: Coordinate, _ at: Date, _ now: Bool) -> [TransitTrip]
    /// The way between a door and a station: by local transit, on foot, or by car where there is neither.
    private struct Way {
        let trip: TransitTrip?
        let drives: Bool
        let distance: Double
        let seconds: Double
        /// How much later than expected it may well be: a train does not wait.
        var margin: Double
        var effort = 0.0
    }
    public let rail: RailPlanner
    private let metadata: TransitMetadata
    private let preferences: LiveSettings.Planning

    public init(rail: RailPlanner, metadata: TransitMetadata, preferences: LiveSettings.Planning = .init()) {
        self.rail = rail; self.metadata = metadata; self.preferences = preferences
    }
    /// Walking further than this to a station is offered only when nothing else goes there.
    static let comfortableWalk = 1_200.0
    static let longestWalk = 2_000.0
    /// Buses and coaches go to every county: a car or taxi only fills in the last stretch.
    static let longestDrive = 20_000.0
    public static func driveSeconds(_ distance: Double) -> Double { 300 + distance * 1.35 / 10 }
    /// A taxi's meter, about: NT$85 to start and NT$25 a kilometre.
    public static func taxiFare(_ distance: Double) -> Double { 85 + max(0, distance * 1.35 - 1_250) / 40 }
    static func walkSeconds(_ distance: Double) -> Double { distance * 1.25 / 1.2 }
    /// Trains are looked at from here on: closer by, the walk to the platform and the wait cost more than they save.
    public static let shortestTrip = 3_000.0

    /// The best of each kind of train, best first; `later` of each trip holds the trains after it.
    public func plan(from origin: Coordinate, to destination: Coordinate, at date: Date, deadline: Date? = nil, now: Bool = true,
                     estimates: EstimateFeed = .init(), city: City) -> [TransitTrip] {
        guard rail.covers(date), origin.distance(to: destination) >= Self.shortestTrip else { return [] }
        let starts = RailPlanner.candidates(near: origin, network: rail.network), ends = RailPlanner.candidates(near: destination, network: rail.network)
        guard !starts.isEmpty, !ends.isEmpty else { return [] }
        let transit = (from: RegionCatalog.shared.region(at: origin) != nil, to: RegionCatalog.shared.region(at: destination) != nil)
        var access: [String: Way] = [:], egress: [String: Way] = [:]
        func ways(_ all: [(station: RailStation, distance: Double)], known: [String: Way], transit: Bool) -> [RailAccess] {
            all.map { item in
                known[item.station.id].map { RailAccess(stationID: item.station.id, seconds: $0.seconds + $0.margin, effort: $0.effort) }
                    ?? RailAccess(stationID: item.station.id, seconds: RailPlanner.estimatedSeconds(distance: item.distance, transit: transit))
            }
        }
        var offers: [RailJourney] = []
        for round in 0..<8 {
            guard !Task.isCancelled else { return [] }
            // The last round keeps to the stations already planned, so no guess is left in the answer.
            let settled = round >= 5
            offers = rail.offers(from: ways(settled ? starts.filter { access[$0.station.id] != nil } : starts, known: access, transit: transit.from),
                                 to: ways(settled ? ends.filter { egress[$0.station.id] != nil } : ends, known: egress, transit: transit.to),
                                 at: date, deadline: deadline)
            // Two families may use the same station; each is planned once, when its first train arrives there.
            var changed = false
            var wanted: [(there: Bool, item: (station: RailStation, distance: Double), at: Date, now: Bool)] = []
            for journey in offers {
                let from = journey.legs[0].from, to = journey.legs.last!.to
                if access[from] == nil, !wanted.contains(where: { $0.there && $0.item.station.id == from }), let item = starts.first(where: { $0.station.id == from }) {
                    // For a train hours away the way there is the one at that hour, not the buses passing now.
                    let soon = now && journey.leave.timeIntervalSince(date) < TripRanking.shortestHold
                    wanted.append((true, item, soon ? date : journey.leave, soon))
                }
                if egress[to] == nil, !wanted.contains(where: { !$0.there && $0.item.station.id == to }), let item = ends.first(where: { $0.station.id == to }) {
                    wanted.append((false, item, journey.legs.last!.arrival, false))
                }
            }
            // Each is a search of its own, so they are made side by side.
            let found = Self.together(wanted.count) { index in
                let (there, item, at, soon) = wanted[index]
                return there ? way(from: origin, to: item.station.coordinate, distance: item.distance, at: at, now: soon, estimates: estimates, transit: transit.from, city: city)
                    : way(from: item.station.coordinate, to: destination, distance: item.distance, at: at, now: false, estimates: .init(), transit: transit.to, city: city)
            }
            for (want, way) in zip(wanted, found) {
                if want.there { access[want.item.station.id] = way } else { egress[want.item.station.id] = way }
                changed = true
            }
            // A rare bus to the station may come in minutes after the train has left: then it is a later train, not none.
            if !changed || settled {
                changed = false
                for journey in offers where round < 7 {
                    let from = journey.legs[0].from
                    guard let a = access[from], let b = egress[journey.legs.last!.to], a.trip != nil, let trip = join(a, journey, b) else { continue }
                    let soon = now && journey.leave.timeIntervalSince(date) < TripRanking.shortestHold
                    let timing = TripRanking.assessment(trip, estimates: soon ? estimates : .init(), at: date, preferences: preferences)
                    guard timing.unavailable, let train = trip.trainIndexes.first, timing.waits.count > train else { continue }
                    // When that bus does bring the rider to the platform, counted from now.
                    let there = trip.planningWalkSeconds.prefix(train + 1).reduce(0, +) + trip.rideSeconds.prefix(train).reduce(0, +)
                        + timing.waits.prefix(train).map(\.seconds).reduce(0, +)
                    access[from]!.margin = max(a.margin + 300, there - a.seconds + 60); changed = true
                }
            }
            if !changed { break }
        }
        /// The way on from a station was planned for the first train to use it. One that gets there at quite another
        /// time has its own: the local bus an hour later is no reason to wait for it off an earlier express.
        var onward: [String: [(arrival: Date, way: Way)]] = [:]
        func wayOn(_ journey: RailJourney, planning: Bool) -> Way? {
            let to = journey.legs.last!.to, arrival = journey.legs.last!.arrival
            guard let first = egress[to] else { return nil }
            guard first.trip != nil, let item = ends.first(where: { $0.station.id == to }) else { return first }
            let nearest = onward[to]?.min { abs($0.arrival.timeIntervalSince(arrival)) < abs($1.arrival.timeIntervalSince(arrival)) }
            if let nearest, abs(nearest.arrival.timeIntervalSince(arrival)) < 300 || !planning { return nearest.way }
            let own = way(from: item.station.coordinate, to: destination, distance: item.distance, at: arrival,
                               now: false, estimates: .init(), transit: transit.to, city: city)
            onward[to, default: []].append((arrival, own))
            return own
        }
        func trip(_ journey: RailJourney, planning: Bool = false) -> TransitTrip? {
            guard let a = access[journey.legs[0].from], let b = wayOn(journey, planning: planning) else { return nil }
            // A train that ends further off than it began took the rider the wrong way.
            if let first = starts.first(where: { $0.station.id == journey.legs[0].from }), let last = ends.first(where: { $0.station.id == journey.legs.last!.to }),
               last.distance >= first.station.coordinate.distance(to: destination) { return nil }
            // Driving most of the distance to sit in a train for the rest is a drive.
            let driven = (a.drives ? a.distance : 0) + (b.drives ? b.distance : 0)
            guard max(a.drives ? a.distance : 0, b.drives ? b.distance : 0) <= Self.longestDrive else { return nil }
            guard driven < origin.distance(to: destination) * 0.5 || (offers.count == 1 && driven < origin.distance(to: destination)) else { return nil }
            return join(a, journey, b)
        }
        // The ways on that the offers will ask for, side by side as well.
        var ahead: [(item: (station: RailStation, distance: Double), arrival: Date)] = []
        for offer in offers {
            let to = offer.legs.last!.to, arrival = offer.legs.last!.arrival
            guard egress[to]?.trip != nil, !ahead.contains(where: { $0.item.station.id == to && abs($0.arrival.timeIntervalSince(arrival)) < 300 }),
                  let item = ends.first(where: { $0.station.id == to }) else { continue }
            ahead.append((item, arrival))
        }
        let waysOn = Self.together(ahead.count) { index in
            way(from: ahead[index].item.station.coordinate, to: destination, distance: ahead[index].item.distance, at: ahead[index].arrival,
                now: false, estimates: .init(), transit: transit.to, city: city)
        }
        for (want, way) in zip(ahead, waysOn) { onward[want.item.station.id, default: []].append((want.arrival, way)) }
        return offers.compactMap { offer in
            guard var result = trip(offer, planning: true), let from = ways(starts.filter { $0.station.id == offer.legs[0].from }, known: access, transit: transit.from).first,
                  let to = ways(ends.filter { $0.station.id == offer.legs.last!.to }, known: egress, transit: transit.to).first else { return nil }
            result.later = rail.following(offer, from: from, to: to, at: date, deadline: deadline).compactMap { trip($0) }
            return result
        }
    }

    /// Results of independent pieces of work, made in parallel and returned in order.
    private static func together<T>(_ count: Int, _ work: (Int) -> T) -> [T] {
        guard count > 1 else { return (0..<count).map(work) }
        var results = [T?](repeating: nil, count: count)
        results.withUnsafeMutableBufferPointer { slots in
            DispatchQueue.concurrentPerform(iterations: count) { slots[$0] = work($0) }
        }
        return results.map { $0! }
    }

    private func way(from: Coordinate, to: Coordinate, distance: Double, at date: Date, now: Bool, estimates: EstimateFeed,
                     transit: Bool, city: City) -> Way {
        // A car only fills in where transit does not go: half an hour is what it takes to prefer one.
        let walk = Self.walkSeconds(distance), drive = Self.driveSeconds(distance)
        
        // The road over the mountains is several times the straight line: that far, a car is no estimate at all.
        let byCar = Way(trip: nil, drives: true, distance: distance, seconds: drive, margin: min(600, drive * 0.3),
                        effort: 1_800 + Self.taxiFare(distance) * 6 + (distance > Self.longestDrive ? 6 * 3_600 : 0))
        func cost(_ seconds: Double, walking: Double = 0) -> Double {
            JourneyPreferenceCost.score(elapsed: seconds, walking: walking, waiting: 0, transfers: 0, rentals: 0, unknownWaits: 0, preferences: preferences)
        }
        var best = (way: byCar, cost: byCar.seconds + byCar.effort)
        if distance <= Self.longestWalk {
            let value = cost(walk, walking: walk)
            if distance <= Self.comfortableWalk || value < best.cost {
                best = (Way(trip: nil, drives: false, distance: distance, seconds: walk, margin: min(300, walk * 0.15), effort: value - walk), value)
            }
        }
        guard transit, distance > 400 else { return best.way }
        for trip in city(from, to, date, now).prefix(12) where !trip.rides.isEmpty {
            let timing = TripRanking.assessment(trip, estimates: estimates, at: date, preferences: preferences)
            // A train is not caught by a bus nobody knows the time of.
            // Nor does anyone on the way wait at a station for hours until the metro opens.
            guard !timing.unavailable, timing.unknownWaits == 0, timing.morningSeconds == 0, timing.score < best.cost else { continue }
            best = (Way(trip: trip, drives: false, distance: distance, seconds: timing.elapsedSeconds,
                        margin: min(420, max(60, timing.latestSeconds - timing.elapsedSeconds)), effort: max(0, timing.score - timing.elapsedSeconds)), timing.score)
        }
        return best.way
    }

    private func join(_ access: Way, _ journey: RailJourney, _ egress: Way) -> TransitTrip? {
        let trains = journey.legs.compactMap(ride)
        guard trains.count == journey.legs.count, let first = trains.first, let last = trains.last else { return nil }
        let before = access.trip?.rides ?? [], after = egress.trip?.rides ?? []
        /// Between two rides of a city trip, as that planner timed it; -1 lets the distance decide.
        func inner(_ trip: TransitTrip?) -> (distances: [Double], seconds: [Double]) {
            guard let trip, trip.rides.count > 1 else { return ([], []) }
            let distances = Array(trip.walkingDistances.dropFirst().dropLast())
            return (distances, distances.indices.map { trip.transferSeconds.indices.contains($0) ? trip.transferSeconds[$0] : -1 })
        }
        let start = inner(access.trip), end = inner(egress.trip)
        var distances = start.distances, seconds = start.seconds
        if let previous = before.last {
            distances.append(street(previous.alighting, first.boarding)); seconds.append(-1)
        }
        for (a, b) in zip(trains, trains.dropFirst()) {
            distances.append(0)
            let station = rail.network.station(a.alighting.stationID)
            seconds.append(a.alighting.stationID == b.boarding.stationID ? station?.changeSeconds ?? 360
                : rail.network.walks(from: a.alighting.stationID).first { $0.to == b.boarding.stationID }?.seconds ?? 600)
        }
        if let next = after.first { distances.append(street(last.alighting, next.boarding)); seconds.append(-1) }
        distances += end.distances; seconds += end.seconds
        var trip = TransitTrip(rides: before + trains + after,
            accessDistance: access.trip?.accessDistance ?? access.distance, egressDistance: egress.trip?.egressDistance ?? egress.distance,
            transferDistance: distances.reduce(0, +), score: RailPlanner.cost(journey, from: journey.leave),
            rideSeconds: (access.trip?.rideSeconds ?? []) + trains.map { $0.train!.seconds } + (egress.trip?.rideSeconds ?? []),
            transferDistances: distances, transferSeconds: seconds)
        var bikes = access.trip?.bikeConnections ?? [:]
        for (index, bike) in egress.trip?.bikeConnections ?? [:] { bikes[index + before.count + trains.count] = bike }
        if !bikes.isEmpty { trip = trip.withBikeConnections(bikes, supplyRisk: access.trip?.planningSupplyRisk ?? 0) }
        if access.drives { trip.drives.insert(0) }
        if egress.drives { trip.drives.insert(trip.rides.count) }
        return trip
    }
    private func street(_ a: BusStop, _ b: BusStop) -> Double {
        let from = metadata.nearestExit(stationID: a.stationID, to: b.coordinate)?.coordinate ?? a.coordinate
        let to = metadata.nearestExit(stationID: b.stationID, to: from)?.coordinate ?? b.coordinate
        return from.distance(to: to)
    }

    /// One train as a ride, with the stations it calls at on the way and the track between them.
    private func ride(_ leg: RailJourney.Leg) -> TransitRide? {
        let network = rail.network, train = leg.train, calls = Array(train.calls[leg.board...leg.alight])
        guard let first = network.station(calls[0].stationID), let last = network.station(calls.last!.stationID),
              let start = network.station(train.calls[0].stationID), let terminus = network.station(train.calls.last!.stationID) else { return nil }
        let id = "rail:" + train.id
        var route = BusRoute(id: id, parentID: "rail:" + train.operatorID + ":" + (train.kind == .hsr ? "hsr" : train.kind.isLocal ? "local" : "express"),
            name: train.kind.name + " " + train.shownNumber, variantName: "", departure: start.name, destination: terminus.name)
        route.englishName = train.kind.englishName + " " + train.shownNumber
        route.englishDeparture = start.englishName; route.englishDestination = terminus.englishName
        route.mode = first.mode; route.lineCode = train.shownNumber; route.lineColor = train.kind.color
        let stops = calls.enumerated().compactMap { index, call -> BusStop? in
            guard let station = network.station(call.stationID) else { return nil }
            var stop = BusStop(id: id + "@" + call.stationID, routeID: route.parentID, stationID: call.stationID, name: station.name,
                               direction: "0", sequence: leg.board + index, coordinate: station.coordinate)
            stop.englishName = station.englishName; stop.mode = station.mode; stop.serviceID = id
            return stop
        }
        guard stops.count == calls.count, stops.count >= 2 else { return nil }
        var ride = TransitRide(route: route, direction: "0", stops: stops, coordinates: network.path(through: calls.map(\.stationID)),
                               boardingAccessSeconds: first.entrySeconds, alightingAccessSeconds: last.exitSeconds)
        func clock(_ minute: Int) -> Date { leg.midnight.addingTimeInterval(Double(minute) * 60) }
        ride.train = RailRun(operatorID: train.operatorID, number: train.shownNumber, kind: train.kind, via: train.via, reserved: train.reserved,
            fare: network.fare(from: leg.from, to: leg.to, kind: train.kind), arrivals: calls.map { clock($0.arrival) }, departures: calls.map { clock($0.departure) })
        return ride
    }
}

extension RailTrainKind {
    /// The colours riders know them by: high-speed orange, 自強 red, 莒光 amber, 區間車 blue.
    public var color: String {
        switch self {
        case .hsr: "#D9541E"
        case .taroko, .puyuma, .emu3000, .tzeChiang: "#C8303A"
        case .chuKuang, .fuHsing: "#B7791F"
        case .fast, .local, .ordinary: "#1F66B2"
        }
    }
}

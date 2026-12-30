import Foundation

/// A proposed YouBike connection: walk to a station that has bikes, ride, and leave the bike
/// where there is somewhere to return it. Distances are straight-line planning estimates;
/// the app replaces them with verified pedestrian routes before showing a trip.
public struct BikeConnection: Sendable, Equatable {
    public let pickup: BikeStation
    public let dropoff: BikeStation
    /// What the two stations reported when this connection was planned.
    public let bikes: Int
    public let docks: Int
    public let accessMeters: Double
    public let rideMeters: Double
    public let egressMeters: Double
    public let accessSeconds: Double
    public let rideSeconds: Double
    public let egressSeconds: Double
    public let handlingSeconds: Double
    public var totalSeconds: Double { accessSeconds + handlingSeconds + rideSeconds + egressSeconds }
    public init(pickup: BikeStation, dropoff: BikeStation, bikes: Int, docks: Int,
                accessMeters: Double, rideMeters: Double, egressMeters: Double,
                accessSeconds: Double, rideSeconds: Double, egressSeconds: Double, handlingSeconds: Double) {
        self.pickup = pickup; self.dropoff = dropoff; self.bikes = bikes; self.docks = docks
        self.accessMeters = accessMeters; self.rideMeters = rideMeters; self.egressMeters = egressMeters
        self.accessSeconds = accessSeconds; self.rideSeconds = rideSeconds; self.egressSeconds = egressSeconds
        self.handlingSeconds = handlingSeconds
    }
}

/// Walking and cycling both take the street, not the straight line between two points.
public enum BikeRouting {
    public static let walkingDetour = 1.25
    public static let walkingSpeed = 1.2
    public static let cyclingDetour = 1.35

    public static func walkingSeconds(_ meters: Double) -> Double { meters * walkingDetour / walkingSpeed }

    /// The best pair of stations for riding from `from` to `to`, or nil when cycling is not a
    /// sensible way to cover this leg. Counts must be current: without them the rider could be
    /// sent to an empty station, so no connection is proposed at all.
    public static func connection(from: Coordinate, to: Coordinate, network: BikeNetwork,
                                  availability: BikeAvailability?, preferences: LiveSettings.Planning = .init(),
                                  at date: Date = Date()) -> BikeConnection? {
        connections(from: from, to: to, network: network, availability: availability,
            preferences: preferences, at: date, limit: 1).first
    }

    /// Keep distinct station pairs until the app can compare their real streets.
    public static func connections(from: Coordinate, to: Coordinate, network: BikeNetwork,
                                   availability: BikeAvailability?, preferences: LiveSettings.Planning = .init(),
                                   at date: Date = Date(), limit: Int = 3) -> [BikeConnection] {
        guard preferences.bikeRouting, let availability, !network.stations.isEmpty,
              from.isInServiceArea, to.isInServiceArea, limit > 0 else { return [] }
        let direct = from.distance(to: to)
        guard direct >= preferences.bikeMinimumRideMeters else { return [] }
        return pairs(from: from, to: to, direct: direct,
            pickupStations: network.stations(near: from, radius: preferences.bikeAccessMeters, limit: network.stations.count),
            dropoffStations: network.stations(near: to, radius: preferences.bikeAccessMeters, limit: network.stations.count),
            availability: availability, preferences: preferences, at: date, limit: limit)
    }
    /// A station with a fresh, active dock holding enough bikes (or free docks) to plan on.
    fileprivate struct UsableStation { let station: BikeStation; let count: Int; let dock: BikeDock }
    /// The first eight usable stations, in the order given.
    fileprivate static func usable(_ stations: [BikeStation], renting: Bool, availability: BikeAvailability,
                                   preferences: LiveSettings.Planning, at date: Date) -> [UsableStation] {
        var result: [UsableStation] = []
        for station in stations {
            guard let dock = availability.dock(station.id, at: date), dock.active else { continue }
            let count = renting ? dock.rentable : dock.returnable
            let needed = renting ? preferences.bikeMinimumBikes : preferences.bikeMinimumDocks
            guard Double(count) >= needed else { continue }
            result.append(UsableStation(station: station, count: count, dock: dock))
            if result.count == 8 { break }
        }
        return result
    }

    fileprivate static func pairs(from: Coordinate, to: Coordinate, direct: Double,
                                  pickupStations: [BikeStation], dropoffStations: [BikeStation],
                                  availability: BikeAvailability, preferences: LiveSettings.Planning,
                                  at date: Date, limit: Int) -> [BikeConnection] {
        let pickups = usable(pickupStations, renting: true, availability: availability, preferences: preferences, at: date)
        guard !pickups.isEmpty else { return [] }
        let dropoffs = usable(dropoffStations, renting: false, availability: availability, preferences: preferences, at: date)
        return pairs(from: from, to: to, direct: direct, pickups: pickups, dropoffs: dropoffs, preferences: preferences, at: date, limit: limit)
    }

    /// Every pair is ranked from its numbers; only the pairs kept become connections.
    fileprivate static func pairs(from: Coordinate, to: Coordinate, direct: Double,
                                  pickups: [UsableStation], dropoffs: [UsableStation],
                                  preferences: LiveSettings.Planning, at date: Date, limit: Int) -> [BikeConnection] {
        guard !pickups.isEmpty, !dropoffs.isEmpty else { return [] }
        struct Pair { let pickup: Int; let dropoff: Int; let access: Double; let ride: Double; let egress: Double; let cost: Double }
        let egresses = dropoffs.map { $0.station.coordinate.distance(to: to) }
        var candidates: [Pair] = []
        for (p, pickup) in pickups.enumerated() {
            let access = from.distance(to: pickup.station.coordinate)
            for (d, dropoff) in dropoffs.enumerated() where dropoff.station.id != pickup.station.id {
                let straight = pickup.station.coordinate.distance(to: dropoff.station.coordinate)
                guard straight >= preferences.bikeMinimumRideMeters, straight <= preferences.bikeMaximumRideMeters,
                      !OpenWater.lies(between: pickup.station.coordinate, and: dropoff.station.coordinate) else { continue }
                let egress = egresses[d]
                // Two detours around the direct line are a walk with extra steps, not a shortcut.
                guard access + straight + egress <= direct * 1.6 + 600 else { continue }
                let ride = straight * cyclingDetour
                // The same arithmetic as BikeConnection.totalSeconds and supplyPenalty(_:).
                let total = walkingSeconds(access) + preferences.bikeHandlingSeconds + ride / preferences.bikeSpeed + walkingSeconds(egress)
                let penalty = stationPenalty(pickup.dock, renting: true, after: 0, at: date) +
                    stationPenalty(dropoff.dock, renting: false, after: max(0 + total, 0), at: date)
                candidates.append(Pair(pickup: p, dropoff: d, access: access, ride: ride, egress: egress, cost: total + penalty))
            }
        }
        func pairID(_ pair: Pair) -> String { pickups[pair.pickup].station.id + ":" + dropoffs[pair.dropoff].station.id }
        return candidates.sorted {
            if $0.cost != $1.cost { return $0.cost < $1.cost }
            let a = pickups[$0.pickup].count, b = pickups[$1.pickup].count
            if a != b { return a > b }
            return pairID($0) < pairID($1)
        }.prefix(min(8, limit)).map { pair in
            let pickup = pickups[pair.pickup], dropoff = dropoffs[pair.dropoff]
            return BikeConnection(pickup: pickup.station, dropoff: dropoff.station,
                bikes: pickup.count, docks: dropoff.count, accessMeters: pair.access, rideMeters: pair.ride, egressMeters: pair.egress,
                accessSeconds: walkingSeconds(pair.access), rideSeconds: pair.ride / preferences.bikeSpeed,
                egressSeconds: walkingSeconds(pair.egress), handlingSeconds: preferences.bikeHandlingSeconds)
        }
    }

    public static func pairID(_ connection: BikeConnection) -> String { connection.pickup.id + ":" + connection.dropoff.id }

    public static func feederConnections(from: Coordinate, to: Coordinate, network: BikeNetwork,
                                         availability: BikeAvailability?, preferences: LiveSettings.Planning = .init(),
                                         at date: Date = Date(), limit: Int = 3) -> [BikeConnection] {
        Array(connections(from:from,to:to,network:network,availability:availability,
            preferences:TransitBikePolicy.feederPreferences(preferences),at:date,limit:8)
            .filter(TransitBikePolicy.isFeederCandidate).prefix(max(0,limit)))
    }

    public static func confirmed(_ station: BikeStation, availability: BikeAvailability?, renting: Bool,
                                 minimum: Int = 2, at date: Date = Date()) -> Bool {
        guard let dock = availability?.dock(station.id, at: date), dock.active else { return false }
        return (renting ? dock.rentable : dock.returnable) >= minimum
    }

    /// An availability preference, not a probability or extra travel time. Sparse or old
    /// reports matter more when the station will only be used later in the journey.
    public static func supplyPenalty(_ connection: BikeConnection, availability: BikeAvailability?,
                                     pickupAfter: Double = 0, dropoffAfter: Double = 0,
                                     at date: Date = Date()) -> Double {
        stationPenalty(availability?.dock(connection.pickup.id, at: date), renting: true, after: pickupAfter, at: date) +
            stationPenalty(availability?.dock(connection.dropoff.id, at: date), renting: false,
                after: max(pickupAfter + connection.totalSeconds, dropoffAfter), at: date)
    }
    fileprivate static func stationPenalty(_ dock: BikeDock?, renting: Bool, after: Double, at date: Date) -> Double {
        guard let dock, dock.active else { return .infinity }
        let count = renting ? dock.rentable : dock.returnable
        guard count >= 2 else { return .infinity }
        let low: Double = count <= 2 ? 120 : count <= 5 ? 60 : 0
        let later = count <= 5 ? min(180, max(0, after - 300) / 5) : 0
        let age = min(180, max(0, date.timeIntervalSince(dock.observedAt) - 120) / 3)
        return low + later + age
    }

    /// Cycling replaces a walk only when it saves real time. What counts as real depends on
    /// what it replaces: a walk of ten minutes is worth cutting by two, while a bus someone is
    /// already waiting for is not worth abandoning for the same two.
    public static func worthRiding(_ connection: BikeConnection?, insteadOfWalking meters: Double,
                                   preferences: LiveSettings.Planning = .init(),
                                   gainSeconds: Double? = nil) -> Bool {
        guard let connection else { return false }
        return walkingSeconds(meters) - connection.totalSeconds >= (gainSeconds ?? preferences.bikeWalkGainSeconds)
    }

    /// A station worth riding to before boarding anything: too far to walk to, close enough to
    /// ride, a real step towards the destination, and with docks free to leave the bike in.
    /// Searching from there can find services no stop within walking distance offers.
    public static func gateway(from: Coordinate, to: Coordinate, network: BikeNetwork,
                               availability: BikeAvailability?, preferences: LiveSettings.Planning = .init(),
                               at date: Date = Date()) -> BikeStation? {
        guard preferences.bikeRouting, let availability, from.isInServiceArea, to.isInServiceArea else { return nil }
        let direct = from.distance(to: to)
        guard direct >= 2_000 else { return nil }
        return network.stations(near: from, radius: min(preferences.bikeMaximumRideMeters, 3_000), limit: 150)
            .filter { station in
                guard from.distance(to: station.coordinate) >= 1_200,
                      direct - station.coordinate.distance(to: to) >= 800 else { return false }
                guard let dock = availability.dock(station.id, at: date), dock.active,
                      Double(dock.returnable) >= preferences.bikeMinimumDocks else { return false }
                return true
            }
            .min { $0.coordinate.distance(to: to) < $1.coordinate.distance(to: to) }
    }

    /// Whether a station the rider is walking towards can still be counted on.
    public static func stillUsable(_ station: BikeStation, availability: BikeAvailability?, renting: Bool,
                                   preferences: LiveSettings.Planning = .init(), at date: Date = Date()) -> Bool {
        guard let dock = availability?.dock(station.id, at: date) else { return true }
        guard dock.active else { return false }
        // One bike or one free dock left is not yet a failure, but it is no longer a plan:
        // the rider is told, and offered the nearest station that still holds a few.
        return renting ? dock.rentable >= 1 : dock.returnable >= 1
    }

    /// The nearest station that can replace one that ran out, for a rider already on the way.
    public static func replacement(for station: BikeStation, network: BikeNetwork, availability: BikeAvailability?,
                                   renting: Bool, preferences: LiveSettings.Planning = .init(),
                                   at date: Date = Date()) -> BikeStation? {
        guard let availability else { return nil }
        return network.stations(near: station.coordinate, radius: 500, limit: 10).first { other in
            guard other.id != station.id, let dock = availability.dock(other.id, at: date), dock.active else { return false }
            let count = renting ? dock.rentable : dock.returnable
            return Double(count) >= (renting ? preferences.bikeMinimumBikes : preferences.bikeMinimumDocks)
        }
    }
}

/// A single synchronous search reuses nearby dock lookups. It never carries counts
/// across queries, so an updated availability snapshot always starts a fresh search.
final class BikeConnectionSearch {
    let network: BikeNetwork
    let availability: BikeAvailability?
    let preferences: LiveSettings.Planning
    let date: Date
    private let feederOnly: Bool
    private var nearby: [Coordinate: [BikeStation]] = [:]
    /// Each point's usable stations, checked once per search instead of once per pair of points.
    private var pickupsNear: [Coordinate: [BikeRouting.UsableStation]] = [:]
    private var dropoffsNear: [Coordinate: [BikeRouting.UsableStation]] = [:]
    init(network: BikeNetwork, availability: BikeAvailability?, preferences: LiveSettings.Planning, at date: Date,
         feederOnly: Bool = false) {
        self.network = network; self.availability = availability
        self.preferences = feederOnly ? TransitBikePolicy.feederPreferences(preferences) : preferences
        self.date = date; self.feederOnly = feederOnly
    }
    func stations(near point: Coordinate) -> [BikeStation] {
        if let cached = nearby[point] { return cached }
        let value = network.stations(near: point, radius: preferences.bikeAccessMeters, limit: network.stations.count)
        nearby[point] = value; return value
    }
    func connections(from: Coordinate, to: Coordinate, limit: Int = 1) -> [BikeConnection] {
        let direct = from.distance(to: to)
        guard preferences.bikeRouting, let availability, !network.stations.isEmpty, limit > 0,
              direct >= preferences.bikeMinimumRideMeters, from.isInServiceArea, to.isInServiceArea else { return [] }
        let pickups = pickupsNear[from] ?? {
            let value = BikeRouting.usable(stations(near: from), renting: true, availability: availability, preferences: preferences, at: date)
            pickupsNear[from] = value; return value
        }()
        guard !pickups.isEmpty else { return [] }
        let dropoffs = dropoffsNear[to] ?? {
            let value = BikeRouting.usable(stations(near: to), renting: false, availability: availability, preferences: preferences, at: date)
            dropoffsNear[to] = value; return value
        }()
        let pairs = BikeRouting.pairs(from: from, to: to, direct: direct, pickups: pickups, dropoffs: dropoffs,
            preferences: preferences, at: date, limit: feederOnly ? 8 : limit)
        return feederOnly ? Array(pairs.filter(TransitBikePolicy.isFeederCandidate).prefix(limit)) : pairs
    }
}

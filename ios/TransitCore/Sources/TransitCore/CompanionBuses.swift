import Foundation

public extension TransitTrip {
    /// Which stops the rider goes between: 300 and 301 from the same stop to the same stop are one way of going there.
    /// Nil with a train, whose departures are choices of their own.
    var corridorID: String? {
        guard !rides.contains(where: { $0.train != nil }) else { return nil }
        return rides.map { ($0.route.mode == .bus ? "" : $0.route.parentID + ":") + $0.boarding.stationID + ">" + $0.alighting.stationID }.joined(separator: "|")
    }
    /// The last bus and where it is left. A trip that rides one stop towards it only waits for the same bus elsewhere.
    var endingID: String? {
        rides.last.flatMap { $0.route.mode == .bus ? "\($0.route.parentID):\($0.direction):\($0.alighting.stationID)" : nil }
    }
}

public extension TransitMetadata {
    /// The other buses from this ride's stop to where it is left, by much the same way: whichever comes first will do.
    /// One of each route, by name.
    func companions(of ride: TransitRide) -> [TransitRide] {
        guard ride.route.mode == .bus, let station = stations[ride.boarding.stationID] else { return [] }
        func length(_ stops: some Collection<BusStop>) -> Double {
            zip(stops, stops.dropFirst()).reduce(0) { $0 + $1.0.coordinate.distance(to: $1.1.coordinate) }
        }
        let end = ride.alighting, longest = length(ride.stops) * 1.2 + 300
        var found: [String: TransitRide] = [:]
        for id in station.stopIDs {
            guard let stop = stops[id], stop.mode == .bus else { continue }
            let parent = route(stop.routeID)?.parentID ?? stop.routeID
            guard parent != ride.route.parentID, found[parent] == nil else { continue }
            for variant in variants(routeID: stop.routeID) {
                let all = orderedStops(routeID: variant.id, direction: stop.direction)
                guard let from = all.firstIndex(where: { $0.stationID == station.id }),
                      let to = all[(from + 1)...].firstIndex(where: { other in
                          other.stationID == end.stationID || other.name == end.name && other.coordinate.distance(to: end.coordinate) < 150
                      }) else { continue }
                let part = Array(all[from...to])
                guard length(part) <= longest else { continue }
                let journey = journey(routeID: variant.id, direction: stop.direction)
                var coordinates: [Coordinate] = []
                if let line = line(variant.id, direction: stop.direction),
                   let first = journey?.anchors.first(where: { $0.stop.id == part.first!.id }), let last = journey?.anchors.first(where: { $0.stop.id == part.last!.id }) {
                    coordinates = line.slice(from: first.match, to: last.match)
                }
                found[parent] = TransitRide(route: variant, direction: stop.direction, stops: part, coordinates: coordinates)
                break
            }
        }
        return found.values.sorted { $0.route.name.localizedStandardCompare($1.route.name) == .orderedAscending }
    }
}

/// A bus that will do as well, and when it comes.
public extension CompanionBus {
    /// How long the first of `rides` is in coming for someone who is at the stop from `date` on, by the timetables. Nil
    /// when none of them says.
    static func wait(_ rides: [TransitRide], metadata: TransitMetadata, from date: Date) -> Double? {
        rides.compactMap { ride -> Double? in
            guard let service = ride.route.servicePlans[ride.direction]?.service(at: date), !service.rests else { return nil }
            let ride = metadata.timed(ride, at: date)
            let wait = BoardingTime.wait(official: nil, readyAt: 0, buffer: 0, service: service, secondsOfDay: BusServiceWindow.secondsOfDay(at: date),
                boardingOffset: ride.boardingOffsetSeconds,
                minimumServiceWait: ride.route.minimumServiceWait(direction: ride.direction, at: date, fullRouteSeconds: ride.fullRouteSeconds))
            return wait.evidence == .unknown ? nil : wait.seconds
        }.min()
    }
}
public struct CompanionBus: Identifiable, Sendable {
    public var id: String { ride.id }
    public let ride: TransitRide
    /// Until it reaches the stop; nil when only the route is known to run.
    public let seconds: Double?
    /// From a report of where the buses are, rather than a timetable.
    public let live: Bool

    /// Those that run at `date`, the soonest first. `reach` is how long the rider needs to the stop: an earlier bus is
    /// gone, and nobody knows when the one after it comes. Without `live`, for a stop reached later, what is on the road now
    /// says nothing, and a route is named when it runs at that hour.
    public static func list(_ rides: [TransitRide], metadata: TransitMetadata, estimates: EstimateFeed, at date: Date, reach: Double = 0, live: Bool = true) -> [CompanionBus] {
        rides.compactMap { ride -> CompanionBus? in
            if let scheduled = metadata.scheduledArrival(ride.boarding, at: date.addingTimeInterval(reach), unless: live ? estimates : nil) {
                switch scheduled.kind {
                case .closed, .resting, .opens: return nil
                // One an hour away, or the first of the morning, is no help at the stop.
                case .next where (scheduled.seconds ?? 0) >= 3_600: return nil
                case .next: return CompanionBus(ride: ride, seconds: scheduled.seconds.map { $0 + reach }, live: false)
                case .every: return CompanionBus(ride: ride, seconds: nil, live: false)
                }
            }
            guard live else {
                let route = ride.route, ride = metadata.timed(ride, at: date), service = route.servicePlans[ride.direction]?.service(at: date)
                guard service?.rests != true, route.minimumServiceWait(direction: ride.direction, at: date, fullRouteSeconds: ride.fullRouteSeconds) < 600 else { return nil }
                return CompanionBus(ride: ride, seconds: nil, live: false)
            }
            guard let seconds = estimates.value(routeID: ride.route.parentID, stopID: ride.boarding.id, at: date), seconds >= 0 else { return nil }
            return CompanionBus(ride: ride, seconds: Double(seconds) >= reach ? Double(seconds) : nil, live: true)
        }.enumerated().sorted { ($0.element.seconds ?? .infinity, $0.offset) < ($1.element.seconds ?? .infinity, $1.offset) }.map(\.element)
    }
}

import Foundation

/// Progress along a verified pedestrian route. The device dot remains at the
/// measured GPS position; this match only trims the route and estimates distance.
public struct WalkingProgress: Sendable {
    public let line: RouteLine
    public let routeDistance: Double
    public let routeSeconds: Double
    public private(set) var match: LineMatch?
    public private(set) var lastFix: Date?
    /// The last fix actually matched to this route. A rejected fix must not erase
    /// distance already covered, or prevent reacquisition after a long gap.
    public private(set) var confirmedAt: Date?
    public private(set) var locationConfirmed = false
    private var lastAccuracy = 0.0
    private var outsideSince: Date?
    private var outsideCount = 0
    private let learnsWalkingPace: Bool
    private var paceSamples: [(along: Double, date: Date)] = []
    public private(set) var observedWalkingSpeed: Double?
    private var paceWeight = 0.0
    public init(coordinates: [Coordinate], distance: Double, seconds: Double, learnsWalkingPace: Bool = true) {
        line = RouteLine(coordinates: coordinates); routeDistance = distance; routeSeconds = seconds
        self.learnsWalkingPace = learnsWalkingPace
    }
    public var needsReroute: Bool { outsideCount >= 3 }
    public var hasConfirmedProgress: Bool { match != nil && confirmedAt != nil }
    public func isFresh(at date: Date) -> Bool {
        locationConfirmed && confirmedAt.map { (-2...20).contains(date.timeIntervalSince($0)) } == true
    }
    public var remainingDistance: Double {
        guard let match, line.length > 0 else { return routeDistance }
        return max(0, routeDistance * (1 - match.along / line.length))
    }
    public var remainingSeconds: Double {
        guard routeDistance > 0 else { return 0 }
        let planned = routeSeconds * remainingDistance / routeDistance
        guard let speed = observedWalkingSpeed else { return planned }
        return planned * (1-paceWeight) + remainingDistance / speed * paceWeight
    }
    public var remainingCoordinates: [Coordinate] {
        guard let match, let end = line.coordinates.last, line.coordinates.count >= 2 else { return line.coordinates }
        return line.slice(from: match, to: LineMatch(coordinate: end, segment: line.coordinates.count - 2,
                                                   along: line.length, distance: 0))
    }
    @discardableResult
    public mutating func update(coordinate: Coordinate, accuracy: Double, timestamp: Date, now: Date) -> Bool {
        guard accuracy.isFinite, accuracy >= 0, accuracy <= 35,
              now.timeIntervalSince(timestamp) >= -2, now.timeIntervalSince(timestamp) <= 15 else {
            locationConfirmed = false; outsideSince = nil; outsideCount = 0; return false
        }
        guard lastFix.map({ timestamp > $0 }) ?? true else { return false }
        if line.length < 1, let end = line.coordinates.last, coordinate.distance(to: end) <= max(10, accuracy) {
            lastFix = timestamp; confirmedAt = timestamp; lastAccuracy = accuracy; locationConfirmed = true; outsideSince = nil; outsideCount = 0
            match = LineMatch(coordinate: end, segment: 0, along: 0, distance: coordinate.distance(to: end))
            return true
        }
        let elapsed = confirmedAt.map { max(0,timestamp.timeIntervalSince($0)) } ?? 0
        let candidates = line.candidates(coordinate, maximumDistance: max(20, accuracy * 1.5))
        // Cycling can advance hundreds of metres between fixes. Bound a return
        // by elapsed time and plausible speed, rather than a permanent 180 m cap.
        let limit = max(45, elapsed * (learnsWalkingPace ? 3 : 12) + accuracy + lastAccuracy)
        let nearby = candidates.filter { candidate in
            match.map { abs(candidate.along - $0.along) <= limit } ?? true
        }
        let best = nearby.min { a, b in
            func score(_ x: LineMatch) -> Double {
                x.distance + (match.map { abs(x.along - $0.along) * 0.05 } ?? x.along * 0.0005)
            }
            return score(a) < score(b)
        }
        lastFix = timestamp; lastAccuracy = accuracy
        if let best {
            if accuracy > 15 { paceSamples = []; observedWalkingSpeed = nil; paceWeight = 0 }
            if learnsWalkingPace, accuracy <= 15 {
                if let latest = paceSamples.last,
                   timestamp.timeIntervalSince(latest.date) > 20 || best.along < latest.along-20 {
                    paceSamples = []; observedWalkingSpeed = nil; paceWeight = 0
                }
                if paceSamples.last.map({ timestamp.timeIntervalSince($0.date) >= 5 }) ?? true {
                    paceSamples.append((best.along,timestamp))
                }
                paceSamples.removeAll { timestamp.timeIntervalSince($0.date) > 90 }
                if let first = paceSamples.first, paceSamples.count >= 4 {
                    let duration = timestamp.timeIntervalSince(first.date), moved = best.along-first.along
                    if duration >= 45, moved >= 30, (0.5...2.5).contains(moved/duration) {
                        observedWalkingSpeed = min(2,max(0.6,moved/duration))
                        paceWeight = min(0.7,duration/120)
                    }
                }
            }
            match = best; confirmedAt = timestamp; locationConfirmed = true; outsideSince = nil; outsideCount = 0
            return true
        }
        locationConfirmed = false
        if outsideSince == nil { outsideSince = timestamp }
        if timestamp.timeIntervalSince(outsideSince!) >= 8 { outsideCount += 1 }
        return false
    }
}

/// The walk out of a station starts at the exit that was planned, not where the rider stands on the
/// platform. Rerouting from the platform drew a way out by another exit than the sign named.
public enum StationExitWalk {
    /// Whether the rider is still on the way from the platform to `exit`. False once they are clearly
    /// outside: farther from the station than its own reach, or going away from that exit.
    public static func stillInside(rider: Coordinate, exit: Coordinate, station: Coordinate) -> Bool {
        let reach = station.distance(to: exit)
        guard reach <= 600 else { return false }
        return rider.distance(to: station) <= max(90, reach) + 40 && rider.distance(to: exit) <= max(90, reach) + 60
    }
}

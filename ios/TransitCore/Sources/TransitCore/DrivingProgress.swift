import Foundation

/// How far a ride in a car has come, from the phone's own position. The driver chooses the road, so leaving the
/// drawn one is no mistake: what is left is then reckoned from here, until a new road has been asked for.
public struct DrivingProgress: Sendable {
    public let line: RouteLine
    public let routeDistance: Double
    public let routeSeconds: Double
    public private(set) var remainingDistance: Double
    /// Straight to the end from the last position; nil before the first one.
    public private(set) var straightDistance: Double?
    public private(set) var confirmedAt: Date?
    /// Has moved as only a car does, so the rider is in it whether or not they said so.
    public private(set) var travelling = false
    private var match: LineMatch?
    private var recent: [(point: Coordinate, date: Date)] = []
    private var outsideSince: Date?
    private var outside = 0.0

    public init(coordinates: [Coordinate], distance: Double, seconds: Double) {
        line = RouteLine(coordinates: coordinates); routeDistance = max(0, distance); routeSeconds = max(0, seconds)
        remainingDistance = max(0, distance)
    }
    public var hasPosition: Bool { confirmedAt != nil }
    public var remainingSeconds: Double { routeDistance > 0 ? routeSeconds * min(1.5, remainingDistance / routeDistance) : 0 }
    /// Close enough to get out.
    public var arriving: Bool { straightDistance.map { $0 <= 120 } == true }
    /// Well off the drawn road, and for long enough not to be a parallel lane or a poor fix.
    public func needsReroute(at date: Date) -> Bool {
        outside > 120 && outsideSince.map { date.timeIntervalSince($0) >= 15 } == true
    }
    public var remainingCoordinates: [Coordinate] {
        guard outsideSince == nil, let match, let end = line.coordinates.last, line.coordinates.count >= 2 else { return line.coordinates }
        return line.slice(from: match, to: LineMatch(coordinate: end, segment: line.coordinates.count - 2, along: line.length, distance: 0))
    }
    @discardableResult
    public mutating func update(coordinate: Coordinate, accuracy: Double, timestamp: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(timestamp)
        guard accuracy.isFinite, (0...100).contains(accuracy), (-2...15).contains(age), confirmedAt.map({ timestamp > $0 }) ?? true,
              let end = line.coordinates.last else { return false }
        let elapsed = confirmedAt.map { timestamp.timeIntervalSince($0) } ?? 0
        confirmedAt = timestamp
        let straight = coordinate.distance(to: end)
        straightDistance = straight
        recent.append((coordinate, timestamp))
        recent.removeAll { timestamp.timeIntervalSince($0.date) > 60 }
        // Farther in a minute than anyone runs, by more than two poor fixes could make up.
        if !travelling, let first = recent.first, timestamp.timeIntervalSince(first.date) >= 15 {
            let moved = coordinate.distance(to: first.point)
            travelling = moved >= max(200, accuracy * 3) && moved / timestamp.timeIntervalSince(first.date) >= 4.5
        }
        // At most 120 km/h along the road since the last position: a road crossing itself is not a shortcut.
        let reach = elapsed * 33 + 150
        let found = line.candidates(coordinate, maximumDistance: max(50, accuracy))
            .filter { candidate in outsideSince != nil || match.map { abs(candidate.along - $0.along) <= reach } ?? true }
            .min { $0.distance < $1.distance }
        if let found {
            match = found; outsideSince = nil; outside = 0
            remainingDistance = line.length > 0 ? routeDistance * max(0, 1 - found.along / line.length) : 0
        } else {
            outside = line.candidates(coordinate, maximumDistance: 5_000).map(\.distance).min() ?? 5_000
            if outsideSince == nil { outsideSince = timestamp }
            remainingDistance = straight * TaxiRide.detour
        }
        return true
    }
}

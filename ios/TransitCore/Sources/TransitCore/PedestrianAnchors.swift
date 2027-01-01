import Foundation

/// Street routers snap a requested location to a nearby walkable path. Keep that
/// verified path and connect only the bounded access offset to its requested anchors.
public struct AnchoredPedestrianPath: Sendable {
    /// A location inside a building may be farther from the public footpath than
    /// the GPS fix's precision. This bounds local building access; it does not
    /// authorize replacing a missing street route with a straight line.
    public static let maximumWalkingAccess = 100.0
    /// The place a rider set out from or is going to may lie off every mapped path: a farm, a riverside, a hall deep in
    /// its grounds. Up to this far the walk is still offered, and the part without a path is said in words; without it
    /// every bus and train there was turned down and only a taxi was left. A stop is never joined this way.
    public static let maximumOffPath = 300.0
    public let coordinates: [Coordinate]
    /// Between the place itself and where the mapped path begins and ends.
    public let startGap: Double, endGap: Double
    public var accessDistance: Double { startGap + endGap }
    public static func make(_ points: [Coordinate], from: Coordinate, to: Coordinate,
                            maximumOffset: Double = 50, openStart: Bool = false, openEnd: Bool = false) -> AnchoredPedestrianPath? {
        guard points.count >= 2, let first = points.first, let last = points.last,
              (points + [from,to]).allSatisfy({ $0.latitude.isFinite && $0.longitude.isFinite &&
                  abs($0.latitude) <= 90 && abs($0.longitude) <= 180 }),
              maximumOffset.isFinite, maximumOffset >= 0 else { return nil }
        let startGap = first.distance(to: from), endGap = last.distance(to: to)
        guard startGap.isFinite, endGap.isFinite,
              startGap <= (openStart ? max(maximumOffset, maximumOffPath) : maximumOffset),
              endGap <= (openEnd ? max(maximumOffset, maximumOffPath) : maximumOffset) else { return nil }
        var path = points
        if startGap > 0.5 { path.insert(from, at: 0) } else { path[0] = from }
        if endGap > 0.5 { path.append(to) } else { path[path.count - 1] = to }
        return AnchoredPedestrianPath(coordinates: path, startGap: startGap, endGap: endGap)
    }
}

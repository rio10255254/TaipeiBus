import Foundation

/// Water nobody walks or cycles over although its shores are close: Kaohsiung's harbour, which only a ferry and a road
/// tunnel cross, and the mouth of the Tamsui river between its two bridges. Stops are first compared by the straight
/// line; without this, Cijin's beach would be 「a twenty-minute walk」 from the stop on the other shore.
enum OpenWater {
    private static let channels: [[(Double, Double)]] = [
        [(22.6208, 120.2560), (22.61736, 120.26451), (22.61614, 120.26872), (22.61605, 120.27141), (22.6130, 120.2771), (22.60664, 120.28179), (22.59404, 120.28951),
         (22.58404, 120.29564), (22.57901, 120.29965), (22.57376, 120.30425), (22.5572, 120.3190), (22.5545, 120.3080), (22.5500, 120.2950)],
        [(25.1725, 121.4202), (25.16939, 121.43113), (25.1655, 121.4372), (25.1613, 121.4436), (25.14838, 121.45106), (25.1340, 121.4549), (25.1300, 121.4560)]
    ]
    private static let boxes = channels.map { line in
        GeoBounds(south: line.map(\.0).min()!, west: line.map(\.1).min()!, north: line.map(\.0).max()!, east: line.map(\.1).max()!)
    }
    static func lies(between a: Coordinate, and b: Coordinate) -> Bool {
        for (line, box) in zip(channels, boxes) {
            guard max(a.latitude, b.latitude) >= box.south, min(a.latitude, b.latitude) <= box.north,
                  max(a.longitude, b.longitude) >= box.west, min(a.longitude, b.longitude) <= box.east else { continue }
            func side(_ p: (Double, Double), _ q: (Double, Double), _ r: (Double, Double)) -> Double { (q.0 - p.0) * (r.1 - p.1) - (q.1 - p.1) * (r.0 - p.0) }
            let from = (a.latitude, a.longitude), to = (b.latitude, b.longitude)
            for (p, q) in zip(line, line.dropFirst()) where (side(from, to, p) > 0) != (side(from, to, q) > 0) && (side(p, q, from) > 0) != (side(p, q, to) > 0) { return true }
        }
        return false
    }
}

extension Coordinate {
    /// The straight distance for someone on foot or a bicycle; endless across water without a bridge.
    func distanceOnFoot(to other: Coordinate) -> Double { OpenWater.lies(between: self, and: other) ? .infinity : distance(to: other) }
}

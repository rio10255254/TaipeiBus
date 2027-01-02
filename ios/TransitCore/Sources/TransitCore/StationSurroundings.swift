import Foundation

/// The stations around a point, nearest first. The screens ask with every frame while the point hardly moves: every
/// station of the country is measured only once it has moved on by some streets, and the few around it after that.
public struct StationSurroundings: Sendable {
    /// The widest radius that may be asked for, and how far the point may move before all are measured again.
    static let widest = 1_200.0, slack = 300.0
    private var centre: Coordinate?, revision: UUID?, around: [Station] = []
    public init() {}

    public mutating func stations(within radius: Double, of point: Coordinate, in metadata: TransitMetadata) -> [Station] {
        if revision != metadata.revision || around.isEmpty || centre.map({ $0.distance(to: point) > Self.slack }) ?? true {
            around = metadata.stations.values.filter { $0.coordinate.distance(to: point) <= Self.widest + Self.slack }
            centre = point; revision = metadata.revision
        }
        var near: [(station: Station, distance: Double)] = []
        for station in around {
            let distance = station.coordinate.distance(to: point)
            if distance <= min(radius, Self.widest) { near.append((station, distance)) }
        }
        near.sort { a, b in a.distance == b.distance ? a.station.id < b.station.id : a.distance < b.distance }
        return near.map(\.station)
    }
}

import Foundation

/// Where the vehicles on their way to a stop stand on a short line that ends at that stop: nearer ones
/// closer to its end, in the order they arrive, and never so close that their times cover one another.
public enum ApproachTrack {
    /// Anything farther than this waits at the far end of the line.
    static let reach = 5_000.0
    /// The centre of each vehicle along `width`, nearest first. The last stretch is drawn larger than the
    /// rest, so a bus can be seen pulling in.
    public static func centres(metres: [Double?], width: Double, slot: Double) -> [Double] {
        guard !metres.isEmpty, width > 0 else { return [] }
        let room = min(slot, width / Double(metres.count)), near = width - room / 2, far = room / 2
        var placed: [Double] = []
        for (index, distance) in metres.enumerated() {
            let share = distance.map { (min(max($0, 0), reach) / reach).squareRoot() } ?? 1
            let behind = placed.last.map { $0 - room } ?? near
            // Room is kept for everything still to be placed behind this one.
            let limit = far + Double(metres.count - 1 - index) * room
            placed.append(max(limit, min(behind, near - share * (near - far))))
        }
        return placed
    }
    /// How far along its ride a vehicle is, between the stop it left and the next one.
    public static func ridden(stops: Int, remaining: Int) -> Double {
        guard stops > 0, remaining > 0 else { return remaining > 0 ? 0 : 1 }
        return min(1, (Double(max(0, stops - remaining)) + 0.5) / Double(stops))
    }
}

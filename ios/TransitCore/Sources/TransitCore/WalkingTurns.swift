import Foundation

/// One written direction of a walk, placed on the walk's own path.
public struct WalkingTurn: Sendable, Equatable {
    public enum Direction: String, Sendable {
        case straight, slightLeft, left, sharpLeft, slightRight, right, sharpRight, back
        /// The arrow drawn for it.
        public var symbol: String {
            switch self {
            case .straight: return "arrow.up"
            case .slightLeft: return "arrow.up.left"
            case .left, .sharpLeft: return "arrow.turn.up.left"
            case .slightRight: return "arrow.up.right"
            case .right, .sharpRight: return "arrow.turn.up.right"
            case .back: return "arrow.uturn.down"
            }
        }
    }
    public let text: String
    /// Metres from the start of the path.
    public let along: Double
    public let direction: Direction
    /// The last direction, which only says that the place is there.
    public let arrives: Bool

    /// Apple's walking steps, each with its own piece of the path. The words tell what to do where that piece
    /// ENDS: 「左轉進入光復南路」 comes with the 26 metres up to the corner, 「抵達目的地」 with the whole last
    /// street (measured with `release/street-probe.swift`). Placed at its beginning, every corner came one
    /// step too early: 「10 m」 for one two hundred metres away.
    ///
    /// The first step is a single place and only says that the walk begins (「從仁愛路四段出發」): no turn, and
    /// the few metres to the footpath made it stand where the first corner belongs.
    public static func make(steps: [(text: String, path: [Coordinate])], on line: RouteLine) -> [WalkingTurn] {
        let begins = steps.count > 1 && steps[0].path.allSatisfy { $0.distance(to: steps[0].path[0]) < 1 }
        return make(steps.dropFirst(begins ? 1 : 0).compactMap { step in step.path.last.map { (step.text, $0) } }, on: line)
    }

    /// Directions in walking order, each with the place it is about. One that is not on the path is
    /// put where the previous one is, so its words are never announced ahead of their turn.
    public static func make(_ steps: [(text: String, place: Coordinate)], on line: RouteLine) -> [WalkingTurn] {
        guard line.length > 1 else { return [] }
        var previous = 0.0
        let placed = steps.compactMap { step -> (text: String, along: Double)? in
            let text = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            func score(_ match: LineMatch) -> Double { match.distance + abs(match.along - previous) * 0.001 }
            let along = line.candidates(step.place, maximumDistance: 40).filter { $0.along >= previous - 10 }
                .min { score($0) < score($1) }?.along ?? previous
            previous = max(previous, along)
            return (text, previous)
        }
        return placed.enumerated().map { index, step in
            let last = index == placed.count - 1 && placed.count > 1 && step.along >= line.length - 40
            return WalkingTurn(text: step.text, along: step.along,
                               direction: direction(at: step.along, on: line, text: step.text), arrives: last)
        }
    }

    /// The next turn ahead of `along`; nil once only the arrival is left. Two directions at one corner are
    /// told by the later one, which says where the walk goes on.
    public static func next(_ turns: [WalkingTurn], after along: Double) -> WalkingTurn? {
        guard let first = turns.first(where: { $0.along > along + 8 }), !first.arrives else { return nil }
        return turns.last { !$0.arrives && $0.along >= first.along && $0.along - first.along < 3 } ?? first
    }

    /// Which way the path goes on at `along`: from the shape of the path, unless the words name the other side.
    static func direction(at along: Double, on line: RouteLine, text: String) -> Direction {
        guard along > 3, along < line.length - 3 else { return .straight }
        func point(_ value: Double) -> Coordinate { line.sample(fraction: min(line.length, max(0, value)) / line.length).0 }
        // Far enough from the corner to see past the short diagonals that path data cuts it with.
        let before = point(along - 18).bearing(to: point(along - 4)), after = point(along + 4).bearing(to: point(along + 18))
        let angle = (after - before + 540).truncatingRemainder(dividingBy: 360) - 180
        let words = text.lowercased()
        let right = words.contains("右轉") || words.contains("靠右") || words.contains("turn right") || words.contains("right turn")
        let left = words.contains("左轉") || words.contains("靠左") || words.contains("turn left") || words.contains("left turn")
        if right != left, right ? angle < 20 : angle > -20 { return right ? .right : .left }
        // 「穿越光復南路並繼續直行」: the path sidesteps to the crossing, the walk goes straight on.
        if !right, !left, abs(angle) < 70, words.contains("直行") || words.contains("continue straight") || words.contains("go straight") { return .straight }
        switch abs(angle) {
        case ..<25: return .straight
        case ..<55: return angle > 0 ? .slightRight : .slightLeft
        case ..<135: return angle > 0 ? .right : .left
        case ..<165: return angle > 0 ? .sharpRight : .sharpLeft
        default: return .back
        }
    }

    /// A distance a walker can use: steps of ten metres, so the figure does not flicker with each fix.
    public static func shownMeters(_ meters: Double) -> Double { max(10, (meters / 10).rounded() * 10) }
}

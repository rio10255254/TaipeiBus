import Foundation

/// The track a train covers between two of its stops, with the height of whatever carries it.
public struct TrackLeg: Sendable {
    public struct Span: Sendable {
        let start: Double, length: Double, profile: MetroHeightProfile, offset: Double, forward: Bool
        public init(start: Double, length: Double, profile: MetroHeightProfile, offset: Double, forward: Bool) {
            self.start = start; self.length = length; self.profile = profile; self.offset = offset; self.forward = forward
        }
    }
    public let line: RouteLine
    let from: Double, to: Double
    let spans: [Span]
    public init(line: RouteLine, from: Double, to: Double, spans: [Span]) {
        self.line = line; self.from = from; self.to = to; self.spans = spans
    }
    public var length: Double { to - from }
    func sample(_ along: Double) -> (coordinate: Coordinate, heading: Double, height: Double) {
        let position = max(0, min(line.length, from + along)), point = line.sample(fraction: position / line.length)
        let height = spans.last { $0.start <= position }.map { span -> Double in
            let local = min(span.length, position - span.start)
            return span.profile.height(at: span.offset + (span.forward ? local : span.length - local))
        } ?? 0
        return (point.0, point.1, height)
    }
}

/// A train placed by its published times alone: nobody reports where it really is, and a late one is still
/// drawn on time. Every screen that shows one says so.
public struct ScheduledTrain: Identifiable, Sendable {
    /// Its own published times, or only how often the line runs (Taichung).
    public enum Basis: Sendable { case timetable, headway }
    public struct Stop: Sendable, Equatable {
        public let stationID: String
        /// Seconds after the service day's midnight; past 86,400 for a train that runs into the next day.
        public let arrival: Double, departure: Double
    }
    public let id: String
    /// `metro:KRTC:R`, `rail:THSR` or `rail:TRA`.
    public let lineID: String
    /// Railways only: what kind of train it is, and the number riders know it by.
    public let kind: RailTrainKind?
    public let number: String
    let via: Int
    public let direction: String
    public let basis: Basis
    public let midnight: Date
    public let stops: [Stop]
    /// What it looks like, and how many cars of it run; an 普快 is a short one.
    public var style: TrainStyle { .of(lineID: lineID, kind: kind) }
    public var cars: Int { kind == .ordinary ? 4 : style.size.cars }
    /// Metres from cab to cab.
    public var length: Double { style.length(cars) }

    /// How long it is drawn at its first and last platforms.
    static let layover = 90.0
    func runs(at seconds: Double) -> Bool {
        seconds >= stops[0].departure - Self.layover && seconds <= stops[stops.count - 1].arrival + Self.layover
    }
}

/// Where a scheduled train is at a moment.
public struct ScheduledPosition: Sendable, Equatable {
    /// The stop it stands at or has just left.
    public let previousIndex: Int
    public let nextIndex: Int
    public let atPlatform: Bool
    /// 0 leaving the previous stop, 1 arriving at the next.
    public let progress: Double
    public let secondsToNext: Double
}

/// A train with its track laid out, ready to be drawn at any moment.
public struct RunningTrain: Identifiable, Sendable {
    public let train: ScheduledTrain
    public var id: String { train.id }
    let legs: [TrackLeg]
    /// Where its operator reports it, how far behind its times it runs.
    public var news: LiveTrainNews?
    /// Seconds of its service day by its own clock: a train three minutes late is where it should have been then.
    private func clock(_ date: Date) -> Double { date.timeIntervalSince(train.midnight) - (news?.lag.value(at: date) ?? 0) }

    public func position(at date: Date) -> ScheduledPosition? {
        let now = clock(date), stops = train.stops
        guard train.runs(at: now) else { return nil }
        // The last stop it has reached.
        var low = 0, high = stops.count
        while high - low > 1 { let middle = (low + high) / 2; if stops[middle].arrival <= now { low = middle } else { high = middle } }
        guard low < stops.count - 1 else { return .init(previousIndex: low, nextIndex: low, atPlatform: true, progress: 0, secondsToNext: 0) }
        let next = stops[low + 1].arrival
        if now < stops[low].departure { return .init(previousIndex: low, nextIndex: low + 1, atPlatform: true, progress: 0, secondsToNext: next - now) }
        let duration = next - stops[low].departure
        return .init(previousIndex: low, nextIndex: low + 1, atPlatform: false,
                     progress: duration > 0 ? min(1, (now - stops[low].departure) / duration) : 1, secondsToNext: max(0, next - now))
    }
    /// Where it stands on its track at a moment, how fast it runs and how far its doors are open.
    public struct Place: Sendable {
        let leg: Int, along: Double
        public let speed: Double, doors: Double
    }
    public func place(at date: Date) -> Place? {
        guard let position = position(at: date), !legs.isEmpty else { return nil }
        let index = min(position.previousIndex, legs.count - 1), stops = train.stops, now = clock(date)
        // At its last stop it stands at the end of the last leg, doors open.
        if position.nextIndex == position.previousIndex {
            return Place(leg: index, along: legs[index].length, speed: 0, doors: TrainPhysics.doors(sinceArrival: now - stops[position.previousIndex].arrival, untilDeparture: .infinity))
        }
        let stop = stops[position.previousIndex]
        if position.atPlatform {
            return Place(leg: index, along: 0, speed: 0, doors: TrainPhysics.doors(sinceArrival: position.previousIndex == 0 ? .infinity : now - stop.arrival, untilDeparture: stop.departure - now))
        }
        let run = TrainPhysics.run(now - stop.departure, duration: stops[position.nextIndex].arrival - stop.departure, length: legs[index].length, style: train.style)
        return Place(leg: index, along: run.distance, speed: run.speed, doors: 0)
    }
    /// The train's middle, or a point `offset` metres ahead of it along its own track.
    public func pose(_ place: Place, at date: Date, offset: Double = 0) -> VehiclePose {
        var index = place.leg, along = place.along + offset
        while along > legs[index].length, index < legs.count - 1 { along -= legs[index].length; index += 1 }
        while along < 0, index > 0 { index -= 1; along += legs[index].length }
        let point = legs[index].sample(along)
        // Past either end of its journey the platform is taken as straight.
        let beyond = along < 0 ? along : max(0, along - legs[index].length)
        return VehiclePose(id: id, coordinate: beyond == 0 ? point.coordinate : point.coordinate.moved(beyond, toward: point.heading), heading: point.heading,
                           stale: false, traveledDistance: 0, observedAt: date, elevation: point.height)
    }
    public func pose(at date: Date, offset: Double = 0) -> VehiclePose? { place(at: date).map { pose($0, at: date, offset: offset) } }
    /// Its next departure from a station it has not left yet.
    public func departure(from stationID: String, at date: Date) -> (index: Int, date: Date)? {
        let lag = news?.lag.value(at: date) ?? 0
        return train.departure(from: stationID, at: date.addingTimeInterval(-lag)).map { ($0.index, $0.date.addingTimeInterval(lag)) }
    }
}
extension ScheduledTrain {
    public func departure(from stationID: String, at date: Date) -> (index: Int, date: Date)? {
        let now = date.timeIntervalSince(midnight)
        guard let index = stops.indices.dropLast().first(where: { stops[$0].stationID == stationID && stops[$0].departure >= now }) else { return nil }
        return (index, midnight.addingTimeInterval(stops[index].departure))
    }
    public func calls(at stationID: String, after index: Int) -> Bool { stops.dropFirst(index + 1).contains { $0.stationID == stationID } }
}
extension Coordinate {
    func moved(_ metres: Double, toward heading: Double) -> Coordinate {
        let radians = heading * .pi / 180
        return Coordinate(latitude: latitude + cos(radians) * metres / 111_320,
                          longitude: longitude + sin(radians) * metres / (111_320 * cos(latitude * .pi / 180)))
    }
}

/// The published departures of a metro joined up into trains.
public enum MetroSchedule {
    /// Whole minutes make a train hurry one hop and dawdle the next: its times follow the official running
    /// times and only drift with the table, averaged over this many stations either way.
    static let smoothing = 3

    public static func trains(network: MetroNetwork, day: Date, operators: Set<String>) -> [ScheduledTrain] {
        let midnight = RailTimetable.calendar.startOfDay(for: day)
        return network.lines.filter { operators.contains($0.operatorID) && $0.mode != .gondola && $0.mode != .ferry }.flatMap { line -> [ScheduledTrain] in
            ["0", "1"].flatMap { direction -> [ScheduledTrain] in
                let patterns = network.patterns.filter { $0.lineID == line.id && $0.direction == direction }
                guard let main = patterns.max(by: { $0.stationIDs.count < $1.stationIDs.count }) else { return [] }
                // Where trains stop differently or turn off, each kind has departures of its own.
                if network.hasOwnTimetables(lineID: line.id) {
                    return patterns.flatMap { joined(network: network, main: $0, patterns: [], midnight: midnight, speed: line.mode == .lightRail ? 15 : 24) }
                }
                return main.stationIDs.contains { network.hasTimetable(stationID: $0, direction: direction) }
                    ? joined(network: network, main: main, patterns: patterns, midnight: midnight, speed: line.mode == .lightRail ? 11 : 18)
                    : spaced(network: network, pattern: main, midnight: midnight)
            }
        }
    }
    private static func train(_ pattern: MetroPattern, _ stops: [ScheduledTrain.Stop], basis: ScheduledTrain.Basis, midnight: Date) -> ScheduledTrain {
        ScheduledTrain(id: "sched-\(pattern.lineID)-\(pattern.direction)-\(stops[0].stationID.split(separator: ":").last!)-\(Int(stops[0].departure / 60))@\(RailTimetable.day(midnight))",
                       lineID: pattern.lineID, kind: nil, number: "", via: 0, direction: pattern.direction, basis: basis, midnight: midnight, stops: stops)
    }
    /// Some published hops are impossibly quick (927 m in 30 s) and their neighbours slow: the line's total
    /// is kept, and shared out so no train has to average more than `speed` metres a second.
    static func plausible(_ pattern: MetroPattern, speed: Double) -> [Double] {
        let runs = pattern.stationIDs.indices.dropLast().map { MetroTrainTimeline.run(pattern, $0) }
        let least = runs.indices.map { pattern.stationCoordinates[$0].distance(to: pattern.stationCoordinates[$0 + 1]) * 1.05 / speed + 18 }
        let short = zip(runs, least).reduce(0) { $0 + max(0, $1.1 - $1.0) }, spare = zip(runs, least).reduce(0) { $0 + max(0, $1.0 - $1.1) }
        guard spare > short else { return runs }
        return zip(runs, least).map { run, least in run < least ? least : run - (run - least) * short / spare }
    }
    /// Kaohsiung, the airport line and New Taipei's light rails publish every departure of every station: a train is the chain of departures one running time apart.
    private static func joined(network: MetroNetwork, main: MetroPattern, patterns: [MetroPattern], midnight: Date, speed: Double) -> [ScheduledTrain] {
        let ids = main.stationIDs, direction = main.direction
        // Every hop the line has: on the circle the last station is followed by the first.
        var hops: [String: (to: String, run: Double, dwell: Double)] = [:]
        for pattern in [main] + patterns.filter({ $0.id != main.id }) {
            let runs = plausible(pattern, speed: speed)
            for i in pattern.stationIDs.indices.dropLast() where hops[pattern.stationIDs[i]] == nil {
                hops[pattern.stationIDs[i]] = (pattern.stationIDs[i + 1], runs[i], MetroTrainTimeline.dwell(pattern, i + 1))
            }
        }
        // A circle train waits up to a few minutes where the next lap begins.
        let lap = hops[ids.last!]?.to == ids[0] ? ids.last! : nil
        let tables = Dictionary(uniqueKeysWithValues: ids.map { ($0, network.departures(stationID: $0, direction: direction, patterns: [main.id], serviceDay: midnight)) })
        struct Node: Hashable { let station: String; let index: Int }
        var next: [Node: Node] = [:], reached = Set<Node>()
        for id in ids {
            guard let hop = hops[id], let from = tables[id], let to = tables[hop.to] else { continue }
            let expected = (hop.run + hop.dwell) / 60, early = 2.6, late = id == lap ? 7.0 : 2.6
            var free = 0
            for (j, minute) in to.enumerated() {
                let choices = from.indices.dropFirst(free).filter { minute > from[$0] && (-early...late).contains(Double(minute - from[$0]) - expected) }
                guard let best = choices.min(by: { abs(Double(minute - from[$0]) - expected) < abs(Double(minute - from[$1]) - expected) }) else { continue }
                next[Node(station: id, index: best)] = Node(station: hop.to, index: j); reached.insert(Node(station: hop.to, index: j)); free = best + 1
            }
        }
        var trains: [ScheduledTrain] = []
        for id in ids {
            for index in tables[id]!.indices where !reached.contains(Node(station: id, index: index)) {
                var chain = [Node(station: id, index: index)]
                while let following = next[chain.last!] { chain.append(following) }
                // Official running times carry the train; the table keeps it on time.
                var clock = [0.0]
                for node in chain.dropLast() { let hop = hops[node.station]!; clock.append(clock.last! + hop.run + hop.dwell) }
                let drift = chain.indices.map { Double(tables[chain[$0].station]![chain[$0].index] * 60) - clock[$0] }
                let laps = chain.map { $0.station == ids[0] && lap != nil }
                let departures = chain.indices.map { i -> Double in
                    // Each lap keeps its own time.
                    let start = laps[...i].lastIndex(of: true) ?? 0, end = laps[(i + 1)...].firstIndex(of: true) ?? chain.count
                    let near = drift[max(start, i - smoothing)...min(end - 1, i + smoothing)]
                    return clock[i] + near.reduce(0, +) / Double(near.count)
                }
                var stops = chain.indices.map { i -> ScheduledTrain.Stop in
                    guard i > 0, let hop = hops[chain[i - 1].station] else { return .init(stationID: chain[i].station, arrival: departures[i] - 60, departure: departures[i]) }
                    let arrival = laps[i] ? min(departures[i] - 10, departures[i - 1] + hop.run) : max(departures[i] - hop.dwell, departures[i - 1] + 20)
                    return .init(stationID: chain[i].station, arrival: arrival, departure: departures[i])
                }
                // The terminal has no departures of its own in this direction.
                if let hop = hops[chain.last!.station], tables[hop.to]?.isEmpty != false {
                    let arrival = departures.last! + hop.run
                    stops.append(.init(stationID: hop.to, arrival: arrival, departure: arrival))
                }
                if stops.count >= 2 { trains.append(train(main, stops, basis: .timetable, midnight: midnight)) }
            }
        }
        return trains
    }
    /// Taichung publishes how often trains leave through the day and each station's first train.
    private static func spaced(network: MetroNetwork, pattern: MetroPattern, midnight: Date) -> [ScheduledTrain] {
        guard let window = network.boardingWindow(routeID: pattern.id, direction: pattern.direction, stationID: pattern.stationIDs[0]) else { return [] }
        let first = Double(window.firstMinute * 60), last = Double(window.lastMinute * 60) + (window.lastMinute <= window.firstMinute ? 86_400 : 0)
        func run(from start: Int, leaving: Double) -> ScheduledTrain {
            var stops = [ScheduledTrain.Stop(stationID: pattern.stationIDs[start], arrival: leaving - 60, departure: leaving)], clock = leaving
            for i in start..<(pattern.stationIDs.count - 1) {
                let arrival = clock + MetroTrainTimeline.run(pattern, i)
                clock = i + 1 == pattern.stationIDs.count - 1 ? arrival : arrival + MetroTrainTimeline.dwell(pattern, i + 1)
                stops.append(.init(stationID: pattern.stationIDs[i + 1], arrival: arrival, departure: clock))
            }
            return train(pattern, stops, basis: .headway, midnight: midnight)
        }
        var trains: [ScheduledTrain] = [], leaving = first
        while leaving < last - 120 {
            trains.append(run(from: 0, leaving: leaving))
            guard let headway = network.activeHeadway(pattern, at: midnight.addingTimeInterval(leaving)) else { break }
            leaving += max(120, (headway.lower + headway.upper) / 2)
        }
        trains.append(run(from: 0, leaving: last))
        // The morning's first trains also start part way along: stations whose first train is earlier than one from the terminal.
        let firsts = pattern.stationIDs.map { id in
            pattern.stationWindows.first { $0.stationID == id }.flatMap { BusServiceWindow(first: $0.first, last: $0.last) }.map { Double($0.firstMinute * 60) }
        }
        for i in firsts.indices.dropFirst().dropLast() {
            guard let own = firsts[i], let before = firsts[i - 1] else { continue }
            if own < before + MetroTrainTimeline.run(pattern, i - 1) - 30 { trains.append(run(from: i, leaving: own)) }
        }
        return trains
    }
}

/// Every scheduled train of a few service days, and the track under those running now. Laying track is
/// slow enough to stay off the main thread, and is kept from one look to the next.
public final class ScheduleBoard: @unchecked Sendable {
    public let trains: [ScheduledTrain]
    private let metro: MetroNetwork, rail: RailNetwork
    private let lock = NSLock()
    private var railLegs: [String: TrackLeg?] = [:]
    private var metroLegs: [String: [String: TrackLeg]] = [:]
    private var laid: [String: RunningTrain] = [:]

    public init(metro: MetroNetwork, rail: RailNetwork, timetables: [RailTimetable], days: [Date], operators: Set<String> = ["KRTC", "KLRT", "TMRT", "TYMC", "NTDLRT", "NTALRT"]) {
        self.metro = metro; self.rail = rail
        trains = days.flatMap { MetroSchedule.trains(network: metro, day: $0, operators: operators) } + timetables.flatMap { table in
            table.trains.filter { $0.calls.count >= 2 }.map { Self.train($0, table) }
        }
    }
    private static func train(_ train: RailTrain, _ table: RailTimetable) -> ScheduledTrain {
        let last = train.calls.count - 1
        var stops: [ScheduledTrain.Stop] = [], left = -Double.infinity
        for (i, call) in train.calls.enumerated() {
            var arrival = Double(call.arrival * 60), departure = Double(call.departure * 60)
            // Published to the minute: a stop with one time still takes a while.
            if i == 0 { arrival = departure - ScheduledTrain.layover }
            else if i < last { arrival = max(left + (departure - left) * 0.6, min(arrival, departure - 35)) }
            else { departure = arrival }
            stops.append(.init(stationID: call.stationID, arrival: arrival, departure: departure)); left = departure
        }
        return ScheduledTrain(id: "rail:\(train.id)@\(table.day)", lineID: "rail:" + train.operatorID, kind: train.kind, number: train.shownNumber, via: train.via,
                              direction: "", basis: .timetable, midnight: table.midnight, stops: stops)
    }
    /// The trains on the move at `date`, and those about to be within `ahead` seconds.
    public func running(at date: Date, ahead: Double = 60, news: [String: LiveTrainNews] = [:]) -> [RunningTrain] {
        lock.lock(); defer { lock.unlock() }
        let wanted = trains.filter { train in
            let now = date.timeIntervalSince(train.midnight) - (news.isEmpty ? 0 : news[train.id]?.lag.value(at: date) ?? 0); return train.runs(at: now) || train.runs(at: now + ahead)
        }
        var result: [String: RunningTrain] = [:]
        for train in wanted { if let ready = laid[train.id] ?? lay(train) { result[train.id] = ready } }
        laid = result
        return wanted.compactMap { train in
            var running = result[train.id]; running?.news = news[train.id]; return running
        }
    }
    private func lay(_ train: ScheduledTrain) -> RunningTrain? {
        var legs: [TrackLeg] = []
        for (a, b) in zip(train.stops, train.stops.dropFirst()) {
            guard let leg = train.kind != nil ? railLeg(a.stationID, b.stationID, via: train.via) : metroLeg(a.stationID, b.stationID, train) else { return nil }
            legs.append(leg)
        }
        return RunningTrain(train: train, legs: legs)
    }
    private func railLeg(_ from: String, _ to: String, via: Int) -> TrackLeg? {
        let key = "\(from)>\(to)|\(via)"
        if let known = railLegs[key] { return known }
        let leg = rail.leg(from: from, to: to, via: via); railLegs[key] = .some(leg)
        return leg
    }
    private func metroLeg(_ from: String, _ to: String, _ train: ScheduledTrain) -> TrackLeg? {
        let key = train.lineID + "|" + train.direction
        if metroLegs[key] == nil {
            var legs: [String: TrackLeg] = [:]
            for pattern in metro.patterns where pattern.lineID == train.lineID && pattern.direction == train.direction {
                let profile = metro.heightProfile(pattern)
                guard let geometry = MetroPatternGeometry(pattern: pattern, profile: profile) else { continue }
                let spans = profile.map { [TrackLeg.Span(start: 0, length: geometry.line.length, profile: $0, offset: 0, forward: true)] } ?? []
                for i in pattern.stationIDs.indices.dropLast() where legs[pattern.stationIDs[i] + ">" + pattern.stationIDs[i + 1]] == nil {
                    legs[pattern.stationIDs[i] + ">" + pattern.stationIDs[i + 1]] = TrackLeg(line: geometry.line, from: geometry.stationAlong[i], to: geometry.stationAlong[i + 1], spans: spans)
                }
            }
            metroLegs[key] = legs
        }
        return metroLegs[key]?[from + ">" + to]
    }
}

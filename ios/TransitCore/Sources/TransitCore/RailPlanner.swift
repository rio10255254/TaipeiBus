import Foundation

/// A station the rider can start from or end at, and how long the way between it and the door takes.
public struct RailAccess: Sendable {
    public let stationID: String
    /// Door to street entrance; the station's own time is added from `RailStation`.
    public let seconds: Double
    /// What the way costs beyond its time, in seconds a rider would give to avoid it: walking, changing, a taxi.
    public let effort: Double
    public init(stationID: String, seconds: Double, effort: Double = 0) { self.stationID = stationID; self.seconds = seconds; self.effort = effort }
}

/// One way by train: its rides, and the times that matter at the door.
public struct RailJourney: Sendable, Identifiable {
    public struct Leg: Sendable, Equatable {
        public let train: RailTrain
        public let board: Int
        public let alight: Int
        public let midnight: Date
        public var from: String { train.calls[board].stationID }
        public var to: String { train.calls[alight].stationID }
        public var departure: Date { midnight.addingTimeInterval(Double(train.calls[board].departure) * 60) }
        public var arrival: Date { midnight.addingTimeInterval(Double(train.calls[alight].arrival) * 60) }
        public static func == (a: Leg, b: Leg) -> Bool { a.train.id == b.train.id && a.board == b.board && a.alight == b.alight && a.midnight == b.midnight }
    }
    public var id: String { legs.map { "\($0.train.id)@\($0.from)-\($0.to)" }.joined(separator: "|") }
    public let legs: [Leg]
    /// The latest moment to leave the door and still be on the platform in time.
    public let leave: Date
    /// At the destination's door.
    public let arrive: Date
    /// Adult fare of the trains, nil when one of them has none published.
    public let fare: Int?
    /// `RailAccess.effort` at both ends.
    public var effort: Double = 0
    /// Fare and effort on one scale: a minute for every NT$10.
    var expense: Double { Double(fare ?? 3_000) * 6 + effort }
    public var changes: Int { legs.count - 1 }
    /// Door to door, without the time before setting out.
    var travel: Double { arrive.timeIntervalSince(leave) }
    /// The longest time spent at a station between two trains.
    var longestChange: Double { zip(legs, legs.dropFirst()).map { $1.departure.timeIntervalSince($0.arrival) }.max() ?? 0 }
    public var usesHighSpeed: Bool { legs.contains { $0.train.kind == .hsr } }
    /// 高鐵, 對號快車 or 區間車: the choice riders make first.
    public var family: String { usesHighSpeed ? "hsr" : legs.allSatisfy { $0.train.kind.isLocal } ? "local" : "express" }
}

/// Finds trains door to door in the published timetable: a profile connection scan. Connections are read once,
/// from the last to the first; for every station it keeps, per number of trains used, each departure that
/// arrives earlier than all later ones. One pass therefore answers 「every sensible train for the rest of the
/// day」, for leaving now, at a set time, or arriving by one, and never offers a train another one beats.
public struct RailPlanner: Sendable {
    private struct Connection { let trip: Int32, call: Int32; let from: Int32, to: Int32; let departure: Int32, arrival: Int32 }
    private struct Trip { let train: RailTrain; let midnight: Date }
    /// One way on from a station: board `trip` at `board`, leave it at `alight`, then follow `next`.
    private struct Entry { let departure: Int32, arrival: Int32; let trip: Int32, board: Int32, alight: Int32; let next: Next? }
    private struct Next { let station: Int32, level: Int8, index: Int32 }

    public let network: RailNetwork
    public let days: [String]
    private let base: Date
    private let trips: [Trip]
    private let connections: [Connection]
    private let stationIndex: [String: Int]
    private let stationIDs: [String]
    /// Changes at each station: to its own trains, and to the other railway's next door.
    private let changes: [[(to: Int, seconds: Int32)]]

    public init(network: RailNetwork, timetables: [RailTimetable]) {
        self.network = network
        let ordered = Dictionary(timetables.map { ($0.day, $0) }, uniquingKeysWith: { a, _ in a }).values.sorted { $0.midnight < $1.midnight }
        days = ordered.map(\.day); base = ordered.first?.midnight ?? .distantPast
        stationIDs = network.stations.map(\.id)
        let index = Dictionary(uniqueKeysWithValues: stationIDs.enumerated().map { ($0.element, $0.offset) }); stationIndex = index
        var trips: [Trip] = [], connections: [Connection] = []
        for table in ordered {
            let shift = Int32(table.midnight.timeIntervalSince(base) / 60)
            for train in table.trains {
                let trip = Int32(trips.count); trips.append(Trip(train: train, midnight: table.midnight))
                for call in 0..<(train.calls.count - 1) {
                    let a = train.calls[call], b = train.calls[call + 1]
                    guard let from = index[a.stationID], let to = index[b.stationID] else { continue }
                    connections.append(Connection(trip: trip, call: Int32(call), from: Int32(from), to: Int32(to),
                        departure: (shift + Int32(a.departure)) * 60, arrival: (shift + Int32(b.arrival)) * 60))
                }
            }
        }
        // Latest first; within a minute a train's later stretch comes before its earlier one.
        self.connections = connections.sorted { ($0.departure, $0.arrival, $0.call) > ($1.departure, $1.arrival, $1.call) }
        self.trips = trips
        changes = network.stations.map { station in
            [(index[station.id]!, Int32(station.changeSeconds))] + network.walks(from: station.id).compactMap { walk in index[walk.to].map { ($0, Int32(walk.seconds)) } }
        }
    }
    /// Whether the timetables cover the hours after `date`.
    public func covers(_ date: Date) -> Bool { days.contains(RailTimetable.day(date)) }

    /// Which trains a search may use, so the cheaper and simpler ways are found next to the fastest.
    public enum Choice: CaseIterable, Sendable {
        case any, noHighSpeed, localOnly
        func allows(_ kind: RailTrainKind) -> Bool { self == .any || (self == .noHighSpeed ? kind != .hsr : kind.isLocal) }
    }

    /// Every train journey that no other beats on leaving later, arriving earlier or changing less, leaving
    /// from `earliest` on within `window` seconds, and arriving by `deadline` when there is one.
    public func journeys(from access: [RailAccess], to egress: [RailAccess], earliest: Date, deadline: Date? = nil,
                         window: Double = 6 * 3_600, maximumChanges: Int = 2, choice: Choice = .any) -> [RailJourney] {
        let levels = maximumChanges + 1
        let start = Int32(max(0, earliest.timeIntervalSince(base))), latest = deadline.map { Int32(max(0, min(1e9, $0.timeIntervalSince(base)))) } ?? .max
        let last = Int32(min(1e9, earliest.timeIntervalSince(base) + window)), horizon = Int32(min(1e9, Double(last) + 14 * 3_600))
        // Getting off is compared with its effort counted in; the clock at the door leaves it out again.
        var out = [Int32](repeating: -1, count: stationIDs.count), efforts = [Int32](repeating: 0, count: stationIDs.count)
        for item in egress {
            guard let i = stationIndex[item.stationID], let station = network.station(item.stationID) else { continue }
            let seconds = Int32(item.seconds + station.exitSeconds + item.effort)
            if out[i] < 0 || seconds < out[i] { out[i] = seconds; efforts[i] = Int32(item.effort) }
        }
        let allowed = trips.map { choice.allows($0.train.kind) }
        let none = (arrival: Int32.max, alight: Int32(-1), next: Next?.none)
        var onboard = [[(arrival: Int32, alight: Int32, next: Next?)]](repeating: [], count: trips.count)
        var profile = [[[Entry]]](repeating: [[Entry]](repeating: [], count: levels), count: stationIDs.count)
        for c in connections {
            guard c.departure <= horizon else { continue }
            if c.departure < start { break }
            let trip = Int(c.trip)
            guard allowed[trip] else { continue }
            if onboard[trip].isEmpty { onboard[trip] = [(arrival: Int32, alight: Int32, next: Next?)](repeating: none, count: levels) }
            for level in 0..<levels {
                // Staying on wins a tie, then getting off here, then changing.
                var best = onboard[trip][level]
                if level == 0, out[Int(c.to)] >= 0 {
                    let arrival = c.arrival + out[Int(c.to)]
                    if arrival < best.arrival, arrival - efforts[Int(c.to)] <= latest { best = (arrival, c.call + 1, nil) }
                }
                if level > 0 {
                    for change in changes[Int(c.to)] {
                        let entries = profile[change.to][level - 1]
                        // Entries leave ever earlier: the last one still leaving after the change is the best.
                        var low = 0, high = entries.count
                        while low < high { let middle = (low + high) / 2; if entries[middle].departure >= c.arrival + change.seconds { low = middle + 1 } else { high = middle } }
                        guard low > 0, entries[low - 1].arrival < best.arrival, entries[low - 1].trip != c.trip else { continue }
                        best = (entries[low - 1].arrival, c.call + 1, Next(station: Int32(change.to), level: Int8(level - 1), index: Int32(low - 1)))
                    }
                }
                guard best.arrival < .max else { continue }
                onboard[trip][level] = best
                let from = Int(c.from)
                if best.arrival < profile[from][level].last?.arrival ?? .max {
                    profile[from][level].append(Entry(departure: c.departure, arrival: best.arrival, trip: c.trip, board: c.call, alight: best.alight, next: best.next))
                }
            }
        }
        var found: [RailJourney] = []
        for item in access {
            guard let i = stationIndex[item.stationID], let station = network.station(item.stationID) else { continue }
            let before = item.seconds + station.entrySeconds
            for level in 0..<levels {
                for entry in profile[i][level] where Double(entry.departure) - before >= Double(start) && Double(entry.departure) - before <= Double(last) {
                    guard let legs = legs(entry, profile: profile) else { continue }
                    var fare: Int? = 0
                    for leg in legs { fare = fare.flatMap { sum in network.fare(from: leg.from, to: leg.to, kind: leg.train.kind).map { sum + $0 } } }
                    let after = Double(stationIndex[legs.last!.to].map { efforts[$0] } ?? 0)
                    found.append(RailJourney(legs: legs, leave: base.addingTimeInterval(Double(entry.departure) - before),
                        arrive: base.addingTimeInterval(Double(entry.arrival) - after), fare: fare, effort: item.effort + after))
                }
            }
        }
        return Self.undominated(found)
    }
    private func legs(_ first: Entry, profile: [[[Entry]]]) -> [RailJourney.Leg]? {
        var legs: [RailJourney.Leg] = [], entry: Entry? = first
        while let now = entry {
            guard legs.count < 6 else { return nil }
            let trip = trips[Int(now.trip)]
            legs.append(RailJourney.Leg(train: trip.train, board: Int(now.board), alight: Int(now.alight), midnight: trip.midnight))
            entry = now.next.map { profile[Int($0.station)][Int($0.level)][Int($0.index)] }
        }
        return legs
    }
    /// Drops a journey when another leaves no earlier, arrives no later, changes no more and costs no more,
    /// in money and effort.
    static func undominated(_ journeys: [RailJourney]) -> [RailJourney] {
        var seen = Set<String>(), kept: [RailJourney] = []
        let ordered = journeys.sorted { a, b in
            a.arrive != b.arrive ? a.arrive < b.arrive : a.leave != b.leave ? a.leave > b.leave : (Double(a.changes), a.expense) < (Double(b.changes), b.expense)
        }
        for j in ordered where seen.insert(j.id).inserted {
            if !kept.contains(where: { $0.leave >= j.leave && $0.changes <= j.changes && $0.expense <= j.expense }) { kept.append(j) }
        }
        return kept
    }

    /// What a rider weighs: the time until arriving, ten minutes for every change, and a minute for every NT$10.
    /// Between ways that arrive alike, the one with less travelling: not the metro to the next station to save $30.
    public static func cost(_ journey: RailJourney, from reference: Date) -> Double {
        journey.arrive.timeIntervalSince(reference) + journey.arrive.timeIntervalSince(journey.leave) * 0.4 + Double(journey.changes) * 600 + journey.expense
    }
    /// The next journeys of the same kind between the same two stations, for missing this one or leaving later;
    /// when arriving by a time, the ones before it.
    public func following(_ journey: RailJourney, from access: RailAccess, to egress: RailAccess, at date: Date, deadline: Date? = nil, limit: Int = 4) -> [RailJourney] {
        let all = journeys(from: [access], to: [egress], earliest: deadline == nil ? journey.leave : max(date, journey.leave.addingTimeInterval(-6 * 3_600)), deadline: deadline,
                           choice: journey.family == "hsr" ? .any : journey.family == "local" ? .localOnly : .noHighSpeed)
            .filter { $0.family == journey.family && $0.id != journey.id && (deadline == nil ? $0.leave > journey.leave : $0.leave < journey.leave) }
            .sorted { deadline == nil ? $0.leave < $1.leave : $0.leave > $1.leave }
        // One journey for each first train: the earliest to arrive.
        var taken: [Date: RailJourney] = [:]
        for j in all where j.arrive < taken[j.legs[0].departure]?.arrive ?? .distantFuture { taken[j.legs[0].departure] = j }
        return Array(all.filter { taken[$0.legs[0].departure]?.id == $0.id }.prefix(limit))
    }
    /// The journeys worth showing, best first: the best of 高鐵, 對號快車 and 區間車.
    public func offers(from access: [RailAccess], to egress: [RailAccess], at date: Date, deadline: Date? = nil) -> [RailJourney] {
        let earliest = deadline.map { max(date, $0.addingTimeInterval(-12 * 3_600)) } ?? date
        // An evening search that ends in the night knows only the last trains: it goes on until the morning's have left.
        var window: Double = 6 * 3_600
        let ends = BusServiceWindow.secondsOfDay(at: date.addingTimeInterval(window))
        if ends < 10 * 3_600 { window += 10 * 3_600 - ends }
        var all: [RailJourney] = []
        for choice in Choice.allCases {
            all += journeys(from: access, to: egress, earliest: earliest, deadline: deadline, window: deadline == nil ? window : 12 * 3_600, choice: choice)
        }
        // Out by train and back to where it left is no way to anywhere.
        all = Self.undominated(all.filter { $0.legs.first?.from != $0.legs.last?.to })
        // Nobody spends the night on a platform to go on with the first train.
        let rested = all.filter { $0.longestChange <= 9_000 }
        if !rested.isEmpty { all = rested }
        // Arriving by a time, the later start is the better one; the fare and changes weigh the same.
        func cost(_ j: RailJourney) -> Double {
            guard let deadline else { return Self.cost(j, from: date) }
            return deadline.timeIntervalSince(j.leave) + Double(j.changes) * 600 + j.expense
        }
        let offers = Dictionary(grouping: all, by: \.family).values.compactMap { $0.min { cost($0) < cost($1) } }.sorted { cost($0) < cost($1) }
        // Slower and no cheaper is not an alternative, and an hour on the way should save its NT$100:
        // nobody rides 區間車 the length of the island to save the price of a lunch.
        func behind(_ a: RailJourney, _ b: RailJourney) -> Double { deadline == nil ? a.arrive.timeIntervalSince(b.arrive) : b.leave.timeIntervalSince(a.leave) }
        return offers.filter { offer in
            !offers.contains { other in
                let extra = behind(offer, other), saving = (other.expense - offer.expense) / 6
                guard other.id != offer.id else { return false }
                let longer = offer.travel - other.travel
                // Arriving a little later after a good night's sleep is not slower.
                let easier = -longer > 2_700 && extra < -longer / 3
                if extra > 0 && !easier && (saving <= 0 || (extra > 2_700 && saving < extra / 36)) { return true }
                // Setting out tomorrow is no alternative to being there tonight.
                if deadline == nil, other.arrive <= offer.leave { return true }
                // Nor is a night in trains around the island, to arrive a little before the first fast one: every
                // hour more on the way has to save NT$150 there.
                return longer > 2_700 && saving < longer / 24 && -extra < longer / 3
            }
        }
    }

    /// Stations worth trying from a point: the near ones, the bigger ones a little further where the fast
    /// trains stop, and the high-speed stations of the area.
    public static func candidates(near point: Coordinate, network: RailNetwork) -> [(station: RailStation, distance: Double)] {
        let all = network.stations.map { station in
            (station: station, distance: station.exits.map { $0.coordinate.distance(to: point) }.min() ?? station.coordinate.distance(to: point))
        }.sorted { $0.distance < $1.distance }
        let tra = all.filter { !$0.station.isHighSpeed }
        var chosen = Array(tra.filter { $0.distance <= 6_000 }.prefix(5))
        if chosen.count < 2 { chosen = Array(tra.prefix(2)) }
        chosen += tra.filter { $0.station.rank <= 1 && $0.distance <= 25_000 }.prefix(3)
        chosen += all.filter { $0.station.isHighSpeed && $0.distance <= 40_000 }.prefix(3)
        // Far from any of them a coach meets the fast trains: 墾丁's at 左營, 96 km away.
        // The nearest of them need not be the one: the coaches to 阿里山 leave from 嘉義, not from 斗六.
        if !chosen.contains(where: { $0.station.isHighSpeed && $0.distance <= 25_000 }) {
            chosen += tra.filter { $0.station.rank <= 1 && $0.distance <= 100_000 }.prefix(2) + all.filter { $0.station.isHighSpeed && $0.distance <= 100_000 }.prefix(3)
        }
        var seen = Set<String>()
        return chosen.filter { seen.insert($0.station.id).inserted }.sorted { $0.distance < $1.distance }
    }
    /// A first guess of the way to a station, before its own route is planned: on foot nearby, by local transit
    /// in a city, by car elsewhere.
    public static func estimatedSeconds(distance: Double, transit: Bool) -> Double {
        let walk = distance * 1.25 / 1.2
        if walk <= 900 { return walk }
        // Beyond a city's own distances a coach goes twice as fast as its buses.
        return min(walk, transit ? 540 + min(distance, 25_000) * 1.35 / 7 + max(0, distance - 25_000) * 1.35 / 15 : 300 + distance * 1.35 / 10)
    }
}

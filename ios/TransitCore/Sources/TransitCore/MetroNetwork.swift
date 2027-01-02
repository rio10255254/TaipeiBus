import Foundation

public struct MetroLine: Codable, Identifiable, Sendable {
    public let id: String
    public let operatorID: String
    public let code: String
    public let name: String
    public let englishName: String
    public let color: String
    public let mode: TransportMode
    public let coordinates: [Coordinate]
}
public struct MetroExit: Codable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let englishName: String
    public let coordinate: Coordinate
    public let accessible: Bool
    /// What the exit's sign in the station shows (「1」, 「2A」, 「M3」); nil where the only exit has no number.
    public var number: String? {
        guard let marker = englishName.range(of: "Exit ", options: .backwards) else { return nil }
        let number = String(englishName[marker.upperBound...])
        return (1...3).contains(number.count) && name.hasSuffix(number) ? number : nil
    }
}
public struct MetroStation: Codable, Identifiable, Sendable {
    public let id: String
    public let operatorID: String
    public let code: String
    public let name: String
    public let englishName: String
    public let coordinate: Coordinate
    public let exits: [MetroExit]
}
public struct MetroPattern: Codable, Identifiable, Sendable {
    public let id: String
    public let lineID: String
    public let direction: String
    public let stationIDs: [String]
    public let stationCoordinates: [Coordinate]
    public let coordinates: [Coordinate]
    public let seconds: [Double]
    public let dwellSeconds: [Double]
    public let firstDeparture: String
    public let lastDeparture: String
    public let headwaySeconds: Double
    public let periods: [MetroServicePeriod]
    public let stationWindows: [MetroStationWindow]
    /// The way round a circle line runs (「順行」), which has no terminal to name.
    public var headsign: String? = nil
    public var englishHeadsign: String? = nil
}
/// Every departure of a station in one direction, where the operator publishes them (Kaohsiung, the airport line and
/// New Taipei's light rails).
public struct MetroTimetable: Codable, Sendable {
    public struct Day: Codable, Sendable {
        public let weekdays: [Int]
        public let holiday: Bool
        /// 「360 8 6 6」: the first departure in minutes after midnight, then the gaps. Trains after
        /// midnight belong to the evening they continue, so they run past 1440.
        public let departures: String
        var minutes: [Int] {
            var total = 0
            return departures.split(separator: " ").compactMap { Int($0) }.map { total += $0; return total }
        }
    }
    public let stationID: String
    public let lineID: String
    public let direction: String
    /// Whose trains these are, on a line where some turn off or turn back earlier; nil when all run alike.
    public var patternID: String? = nil
    public let days: [Day]
}
public struct MetroStationWindow: Codable, Sendable {
    public let stationID: String
    public let first: String
    public let last: String
}
public struct MetroServicePeriod: Codable, Sendable {
    public let weekdays: [Int]
    public let holiday: Bool
    public let start: String
    public let end: String
    public let minimumSeconds: Double
    public let maximumSeconds: Double
}
public struct MetroTransfer: Codable, Sendable {
    public let from: String
    public let to: String
    public let seconds: Double
    public let instructions: String
    public let external: Bool
}
public struct MetroNetwork: Codable, Sendable {
    public let schema: Int
    public let generatedAt: String
    public let source: String
    public let lines: [MetroLine]
    public let stations: [MetroStation]
    public let patterns: [MetroPattern]
    public let transfers: [MetroTransfer]
    private var timetables: [MetroTimetable]? = nil
    /// Departures by station and direction, unpacked once: the days they run and their minutes.
    private var departures: [String: [(patternID: String?, days: [(weekdays: Set<Int>, holiday: Bool, minutes: [Int])])]] = [:]
    /// A platform's trains of several services in one list, put together once: a search asks for the same few thousands of times.
    private final class Merged: @unchecked Sendable {
        private let lock = NSLock()
        private var lists: [String: [Int]] = [:]
        func list(_ key: String, _ make: () -> [Int]) -> [Int] {
            lock.lock(); defer { lock.unlock() }
            if let known = lists[key] { return known }
            let value = make(); lists[key] = value; return value
        }
    }
    private var merged = Merged()
    /// For each line, those that run on its track as well: the airport line's express and ordinary trains.
    private var companions: [String: Set<String>] = [:]
    /// These lines and any others on their track.
    public func sharingTrack(_ lines: Set<String>) -> Set<String> { lines.reduce(into: lines) { $0.formUnion(companions[$1] ?? []) } }
    /// Track heights, attached from MetroLevels after decoding.
    public internal(set) var heightProfiles: [String: MetroHeightProfile] = [:]
    /// Some providers assign a shared station's entrances only to one line code.
    /// Keep the raw catalog unchanged for map deduplication; station lookup resolves
    /// missing exits through explicitly documented indoor interchanges.
    private var sharedStationExits: [String: [MetroExit]] = [:]
    private enum CodingKeys: String, CodingKey { case schema, generatedAt, source, lines, stations, patterns, transfers, timetables }
    public static let empty = MetroNetwork(schema: 1, generatedAt: "", source: "", lines: [], stations: [], patterns: [], transfers: [])
    public init(data: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: data)
        guard schema == 1, stations.count <= 500, patterns.count <= 150,
              Set(stations.map(\.id)).count == stations.count,
              Set(lines.map(\.id)).count == lines.count else { throw FeedError.invalid("Metro network schema") }
        let ids = Set(stations.map(\.id)), lineIDs = Set(lines.map(\.id))
        guard stations.allSatisfy({ $0.coordinate.latitude.isFinite && $0.coordinate.longitude.isFinite && !$0.name.isEmpty }),
              patterns.allSatisfy({ lineIDs.contains($0.lineID) && ["0", "1"].contains($0.direction) &&
                  $0.stationIDs.count >= 2 && $0.stationIDs.allSatisfy(ids.contains) &&
                  $0.stationCoordinates.count == $0.stationIDs.count &&
                  $0.seconds.count == $0.stationIDs.count - 1 && $0.seconds.allSatisfy({ $0.isFinite && $0 > 0 && $0 < 1800 }) }) else {
            throw FeedError.invalid("Metro network topology")
        }
        for table in timetables ?? [] {
            departures[table.stationID + "|" + table.direction, default: []].append((table.patternID, table.days.map { (Set($0.weekdays), $0.holiday, $0.minutes) }))
        }
        timetables = nil
        for (_, lines) in drawnPatterns where lines.count > 1 { for line in lines { companions[line] = lines } }
        let lookup = Dictionary(uniqueKeysWithValues: stations.map { ($0.id, $0) })
        let links = Dictionary(grouping: transfers.filter { !$0.external && $0.from != $0.to }, by: \.from)
        for origin in stations where origin.exits.isEmpty {
            var visited: Set<String> = [origin.id], queue = [origin.id], exits: [String: MetroExit] = [:]
            while !queue.isEmpty {
                let id = queue.removeFirst()
                for link in links[id] ?? [] {
                    guard let other = lookup[link.to], other.name == origin.name,
                          other.coordinate.distance(to: origin.coordinate) <= 400,
                          visited.insert(other.id).inserted else { continue }
                    queue.append(other.id)
                    for exit in other.exits { exits[exit.id] = exit }
                }
            }
            if !exits.isEmpty { sharedStationExits[origin.id] = exits.keys.sorted().compactMap { exits[$0] } }
        }
    }
    private init(schema: Int, generatedAt: String, source: String, lines: [MetroLine], stations: [MetroStation], patterns: [MetroPattern], transfers: [MetroTransfer]) {
        self.schema = schema; self.generatedAt = generatedAt; self.source = source; self.lines = lines
        self.stations = stations; self.patterns = patterns; self.transfers = transfers
    }
    /// The patterns whose track the map draws, each with every line that runs there: short workings lie on the whole
    /// route, and an express on the track of the ordinary trains.
    public var drawnPatterns: [(pattern: MetroPattern, lineIDs: Set<String>)] {
        let candidates = patterns.filter { $0.direction == "0" }.sorted { $0.stationIDs.count > $1.stationIDs.count }
        var drawn: [(pattern: MetroPattern, stations: Set<String>, lineIDs: Set<String>)] = []
        for pattern in candidates {
            let own = Set(pattern.stationIDs)
            // A circle's two halves share their stations, yet each has the stretch the other lacks.
            if pattern.headsign == nil, let index = drawn.firstIndex(where: { own.isSubset(of: $0.stations) }) { drawn[index].lineIDs.insert(pattern.lineID) }
            else { drawn.append((pattern, own, [pattern.lineID])) }
        }
        return drawn.map { ($0.pattern, $0.lineIDs) }
    }
    public func line(_ id: String) -> MetroLine? { lines.first { $0.id == id } }
    /// The line a station's code names (「R10」 → R). Codes repeat between cities: R10 is 台北車站 and 美麗島.
    public func line(of station: MetroStation) -> MetroLine? {
        lines.first { $0.operatorID == station.operatorID && station.code.hasPrefix($0.code) }
    }
    /// `patterns`: only the departures of trains that run these, on a line whose trains differ.
    public func hasTimetable(stationID: String, direction: String, patterns: Set<String>? = nil) -> Bool {
        departures[stationID + "|" + direction]?.contains { Self.wanted($0.patternID, patterns) } ?? false
    }
    /// Whether each of a line's patterns has departures of its own.
    func hasOwnTimetables(lineID: String) -> Bool {
        guard let pattern = patterns.first(where: { $0.lineID == lineID }) else { return false }
        return pattern.stationIDs.contains { departures[$0 + "|" + pattern.direction]?.contains { $0.patternID != nil } ?? false }
    }
    private static func wanted(_ id: String?, _ patterns: Set<String>?) -> Bool { id == nil || patterns == nil || patterns!.contains(id!) }
    /// The departures published for a station around `date`, in minutes from that day's midnight: last
    /// night's trains still running are below their own time by a day, tomorrow's first are above 1440.
    public func departures(stationID: String, direction: String, patterns: Set<String>? = nil, at date: Date) -> [Int] {
        guard hasTimetable(stationID: stationID, direction: direction, patterns: patterns) else { return [] }
        func minutes(_ offset: Int) -> [Int] {
            guard let day = RailTimetable.calendar.date(byAdding: .day, value: offset, to: date) else { return [] }
            return departures(stationID: stationID, direction: direction, patterns: patterns, serviceDay: day).map { $0 + offset * 1440 }
        }
        return minutes(-1).filter { $0 >= 0 } + minutes(0) + minutes(1).prefix(12)
    }
    /// One service day's departures, in minutes from its midnight; the last ones run past 1440.
    public func departures(stationID: String, direction: String, patterns: Set<String>? = nil, serviceDay day: Date) -> [Int] {
        guard let tables = departures[stationID + "|" + direction]?.filter({ Self.wanted($0.patternID, patterns) }), !tables.isEmpty else { return [] }
        let weekday = RailTimetable.calendar.component(.weekday, from: day) - 1, holiday = TransitServiceCalendar.isHoliday(day) && !(weekday == 0 || weekday == 6)
        func own() -> [[Int]] { tables.compactMap { table in ((holiday ? table.days.first { $0.holiday } : nil) ?? table.days.first { $0.weekdays.contains(weekday) })?.minutes } }
        if tables.count == 1 { return own().first ?? [] }
        return merged.list("\(stationID)|\(direction)|\(weekday)|\(holiday)|\(tables.map { $0.patternID ?? "" })") { Array(Set(own().joined())).sorted() }
    }
    public func station(_ id: String) -> MetroStation? {
        guard let station = stations.first(where: { $0.id == id }) else { return nil }
        guard station.exits.isEmpty, let exits = sharedStationExits[id] else { return station }
        return MetroStation(id: station.id, operatorID: station.operatorID, code: station.code,
            name: station.name, englishName: station.englishName, coordinate: station.coordinate, exits: exits)
    }
    public func pattern(_ id: String, direction: String) -> MetroPattern? { patterns.first { $0.id == id && $0.direction == direction } }
    public func canServe(_ ride: TransitRide, patternID: String, direction: String, destinationStationID: String) -> Bool {
        guard direction == ride.direction, let pattern = pattern(patternID, direction: direction),
              let planned = self.pattern(ride.route.id, direction: direction), pattern.lineID == planned.lineID,
              let board = pattern.stationIDs.firstIndex(of: ride.boarding.stationID),
              let destination = pattern.stationIDs.firstIndex(of: destinationStationID),
              destination >= board + ride.stops.count - 1,
              board + ride.stops.count <= pattern.stationIDs.count else { return false }
        return Array(pattern.stationIDs[board..<(board + ride.stops.count)]) == ride.stops.map(\.stationID)
    }
    /// Whether trains from the same platform that run at this hour turn back before this ride ends, or pass its stop.
    public func someTrainsMiss(_ ride: TransitRide, at date: Date) -> Bool {
        guard let planned = pattern(ride.route.id, direction: ride.direction) else { return false }
        return patterns.contains { other in
            guard other.lineID == planned.lineID, other.direction == ride.direction, activeHeadway(other, at: date) != nil,
                  let board = other.stationIDs.firstIndex(of: ride.boarding.stationID), board < other.stationIDs.count - 1 else { return false }
            return !other.stationIDs[board...].contains(ride.alighting.stationID)
        }
    }
    public func ridingSeconds(routeID: String, direction: String, from: String, to: String) -> Double? {
        guard let pattern = pattern(routeID, direction: direction),
              let first = pattern.stationIDs.firstIndex(of: from), let last = pattern.stationIDs.firstIndex(of: to), last > first else { return nil }
        var total: Double = pattern.seconds[first..<last].reduce(0.0, +)
        for index in (first + 1)..<last {
            total += pattern.dwellSeconds.indices.contains(index) ? pattern.dwellSeconds[index] : 20.0
        }
        return total
    }
    public func nearestExit(stationID: String, to point: Coordinate) -> MetroExit? {
        station(stationID)?.exits.min { $0.coordinate.distance(to: point) < $1.coordinate.distance(to: point) }
    }
    /// The headway band a pattern is actually running at, or nil when the timetable says
    /// it does not run in this period (published as 0 for short-turn and branch services).
    public func activeHeadway(_ pattern: MetroPattern, at date: Date) -> (lower: Double, upper: Double)? {
        let weekday = TaipeiClock.weekday(date)
        let time = BusServiceWindow.secondsOfDay(at: date), holiday = TransitServiceCalendar.isHoliday(date)
        let holidayProfile = holiday && pattern.periods.contains { $0.holiday }
        let period = pattern.periods.first {
            guard (holidayProfile ? $0.holiday : $0.weekdays.contains(weekday)),
                  let window = BusServiceWindow(first: $0.start, last: $0.end) else { return false }
            let first = Double(window.firstMinute * 60), last = Double(window.lastMinute * 60)
            return first < last ? time >= first && time < last : time >= first || time < last
        }
        let lower = period?.minimumSeconds ?? pattern.headwaySeconds
        let upper = period?.maximumSeconds ?? pattern.headwaySeconds
        guard lower > 0, upper > 0, lower.isFinite, upper.isFinite else { return nil }
        return (lower, max(lower, upper))
    }
    public func service(routeID: String, direction: String, at date: Date) -> BusDayService? {
        guard let pattern = pattern(routeID, direction: direction) else { return nil }
        let window = BusServiceWindow(first: pattern.firstDeparture, last: pattern.lastDeparture)
        let headway = activeHeadway(pattern, at: date).map { BusHeadway(lowerSeconds: $0.lower, upperSeconds: $0.upper) }
        return BusDayService(window: window, headway: headway, atStop: true)
    }
    /// The first trains of the next morning from `from`, in minutes from the midnight before `date`, when nothing runs
    /// from there any more and service begins within twelve hours (the gondola closes at ten and opens at nine). Only the first is published; the rest follow at that
    /// hour's headway. Given for today and tomorrow, so that they also hold for someone setting out after midnight.
    func morningDepartures(lineID: String, direction: String, from: String, to: String?, at date: Date) -> [Int] {
        let midnight = TaipeiClock.midnight(date), now = BusServiceWindow.secondsOfDay(at: date) / 60
        var best: (first: Int, headway: Double)?
        for candidate in patterns where candidate.lineID == lineID && candidate.direction == direction {
            guard let start = candidate.stationIDs.firstIndex(of: from), start < candidate.stationIDs.count - 1 else { continue }
            if let to { guard let end = candidate.stationIDs.firstIndex(of: to), end > start else { continue } }
            guard let window = boardingWindow(routeID: candidate.id, direction: direction, stationID: from),
                  !isOperating(routeID: candidate.id, direction: direction, stationID: from, at: date) else { return [] }
            let first = window.firstMinute + (Double(window.firstMinute) < now ? 1440 : 0)
            guard Double(first) - now <= 720,
                  let headway = activeHeadway(candidate, at: midnight.addingTimeInterval(Double(first) * 60 + 60)) else { continue }
            if best.map({ first < $0.first }) ?? true { best = (first, headway.upper / 60) }
        }
        guard let best else { return [] }
        let trains = stride(from: Double(best.first), through: Double(best.first) + 120, by: max(1, best.headway)).map { Int($0.rounded(.up)) }
        // Asked before midnight or about a moment after it, they are the same trains: counted from either day.
        return best.first >= 1440 ? trains.map { $0 - 1440 } + trains : trains + trains.map { $0 + 1440 }
    }
    /// When the lines near a place open in the morning, if the metro there has closed for the night: the airport line
    /// half an hour before the others.
    func morningOpenings(near place: Coordinate, within meters: Double, at date: Date) -> [Date] {
        let midnight = TaipeiClock.midnight(date), now = BusServiceWindow.secondsOfDay(at: date) / 60
        let near = Set(stations.filter { $0.coordinate.distance(to: place) <= meters }.map(\.id))
        guard !near.isEmpty else { return [] }
        // A line opens with its first train of the day; one that runs only in the afternoon or late at night opens nothing.
        var opening: [String: Int] = [:]
        for pattern in patterns where ![.gondola, .ferry].contains(line(pattern.lineID)?.mode) {
            for id in pattern.stationIDs.dropLast() where near.contains(id) {
                guard let window = boardingWindow(routeID: pattern.id, direction: pattern.direction, stationID: id) else { continue }
                opening[pattern.lineID] = min(opening[pattern.lineID] ?? .max, window.firstMinute)
            }
        }
        let firsts = opening.values.map { Double($0) < now ? $0 + 1_440 : $0 }.filter { Double($0) - now <= 480 }.sorted()
        // Lines that open within ten minutes of one another open together.
        return firsts.reduce(into: [Int]()) { if $0.isEmpty || $1 > $0.last! + 10 { $0.append($1) } }.map { midnight.addingTimeInterval(Double($0) * 60) }
    }
    /// Every train that can actually take the rider from `from` to `to` counts, not only the
    /// planned pattern: on a trunk shared by full-length and short-turn services the combined
    /// frequency is what a rider on the platform experiences. Patterns that are not running
    /// now, or not yet serving this station, are left out. Without `to`, a train only needs
    /// to continue beyond `from`.
    public func combinedService(routeID: String, direction: String, from: String, to: String? = nil, at date: Date) -> BusDayService? {
        guard let base = pattern(routeID, direction: direction) else { return nil }
        var lowerRate = 0.0, upperRate = 0.0
        // The hours of this platform: from its first train to its last, whichever service runs it.
        var hours: (first: Int, last: Int)?, serving = Set<String>()
        for candidate in patterns where candidate.lineID == base.lineID && candidate.direction == direction {
            guard let start = candidate.stationIDs.firstIndex(of: from), start < candidate.stationIDs.count - 1 else { continue }
            if let to { guard let end = candidate.stationIDs.firstIndex(of: to), end > start else { continue } }
            serving.insert(candidate.id)
            guard let headway = activeHeadway(candidate, at: date),
                  let own = boardingWindow(routeID: candidate.id, direction: direction, stationID: from) else { continue }
            guard isOperating(own, stationID: from, direction: direction, patternID: candidate.id, at: date) else { continue }
            let last = own.lastMinute + (own.lastMinute <= own.firstMinute ? 1440 : 0)
            hours = (min(hours?.first ?? own.firstMinute, own.firstMinute), max(hours?.last ?? last, last))
            lowerRate += 1 / headway.lower; upperRate += 1 / headway.upper
        }
        func clock(_ minute: Int) -> String { String(format: "%02d:%02d", minute / 60 % 24, minute % 60) }
        let window = hours.flatMap { BusServiceWindow(first: clock($0.first), last: clock($0.last)) }
        // Published departures say when the trains leave, which beats how often they do.
        if hasTimetable(stationID: from, direction: direction, patterns: serving) {
            let headway = lowerRate > 0 && serving.count > 1 ? BusHeadway(lowerSeconds: 1 / lowerRate, upperSeconds: 1 / upperRate)
                : activeHeadway(base, at: date).map { BusHeadway(lowerSeconds: $0.lower, upperSeconds: $0.upper) }
            return BusDayService(window: window, headway: headway, departures: departures(stationID: from, direction: direction, patterns: serving, at: date), atStop: true)
        }
        guard lowerRate > 0, upperRate > 0 else {
            return BusDayService(window: window, headway: nil,
                departures: morningDepartures(lineID: base.lineID, direction: direction, from: from, to: to, at: date), atStop: true)
        }
        return BusDayService(window: window, headway: BusHeadway(lowerSeconds: 1 / lowerRate, upperSeconds: 1 / upperRate), atStop: true)
    }
    /// Expected platform wait for a rider arriving at a random moment: half the headway on
    /// average, never more than one full headway. Rounded to whole minutes for display.
    public static func expectedWait(_ headway: BusHeadway) -> (typical: Double, longest: Double) {
        (headway.midpoint / 2, headway.upperSeconds)
    }
    public func boardingWindow(routeID: String, direction: String, stationID: String) -> BusServiceWindow? {
        guard let p = pattern(routeID, direction: direction) else { return nil }
        if let value = p.stationWindows.first(where: { $0.stationID == stationID }) {
            return BusServiceWindow(first: value.first, last: value.last)
        }
        // A terminal departure does not imply that all intermediate stations close then.
        guard let window = BusServiceWindow(first: p.firstDeparture, last: p.lastDeparture),
              let index = p.stationIDs.firstIndex(of: stationID) else { return nil }
        let offset = Int((p.seconds.prefix(index).reduce(0,+) + p.dwellSeconds.prefix(index + 1).reduce(0,+)) / 60)
        func clock(_ minute: Int) -> String { let v = minute % 1440; return String(format: "%02d:%02d", v / 60, v % 60) }
        return BusServiceWindow(first: clock(window.firstMinute + offset), last: clock(window.lastMinute + offset))
    }
    /// Do not propose overnight waiting as an ordinary available metro connection.
    public func isOperating(routeID: String, direction: String, stationID: String, at date: Date) -> Bool {
        guard let window = boardingWindow(routeID: routeID, direction: direction, stationID: stationID) else { return false }
        return isOperating(window, stationID: stationID, direction: direction, patternID: routeID, at: date)
    }
    /// Whether any service of the line still takes the rider there: after the last train to the far end of the airport
    /// line, one as far as the airport leaves a quarter of an hour later.
    public func isOperating(routeID: String, direction: String, from: String, to: String, at date: Date) -> Bool {
        guard let base = pattern(routeID, direction: direction) else { return false }
        return patterns.contains { candidate in
            guard candidate.lineID == base.lineID, candidate.direction == direction, let start = candidate.stationIDs.firstIndex(of: from),
                  let end = candidate.stationIDs.firstIndex(of: to), end > start else { return false }
            return isOperating(routeID: candidate.id, direction: direction, stationID: from, at: date)
        }
    }
    private func isOperating(_ window: BusServiceWindow, stationID: String, direction: String, patternID: String, at date: Date) -> Bool {
        let t = BusServiceWindow.secondsOfDay(at: date), first = Double(window.firstMinute * 60), last = Double(window.lastMinute * 60)
        let open = first <= last ? t >= first && t <= last : t >= first || t <= last
        guard hasTimetable(stationID: stationID, direction: direction, patterns: [patternID]) else { return open }
        // A train at 23:23 is one to wait for at 23:20, though it is the first of its kind.
        // Yesterday's last trains and tomorrow's first are near only around midnight.
        let near = t...(t + (open ? 5_400 : 1_800))
        return (t < 14_400 ? [0, -1] : near.upperBound > 86_400 ? [0, 1] : [0]).contains { offset in
            guard let day = offset == 0 ? date : RailTimetable.calendar.date(byAdding: .day, value: offset, to: date) else { return false }
            let list = departures(stationID: stationID, direction: direction, patterns: [patternID], serviceDay: day), shift = offset * 1_440
            let next = list.partitioningIndex { Double(($0 + shift) * 60) >= near.lowerBound }
            return next < list.count && Double((list[next] + shift) * 60) <= near.upperBound
        }
    }
    /// How riders tell the other cities' lines from Taipei's of the same colour: 「高捷紅線」, 「中捷綠線」.
    private static let cityNames = ["KRTC": "高捷", "KLRT": "高雄", "TMRT": "中捷", "TYMC": "機捷"]
    public func attach(to metadata: inout TransitMetadata) {
        metadata.metro = self
        let lookup = Dictionary(uniqueKeysWithValues: stations.map { ($0.id, $0) })
        for station in stations {
            let lineName = line(of: station)?.name ?? ""
            var value = Station(id: station.id, name: station.name, coordinate: station.coordinate,
                address: station.code + " · " + lineName, bearing: station.code, stopIDs: [])
            value.englishName = station.englishName; value.mode = .metro
            value.searchNames = [station.code, "捷運" + station.name, station.englishName]
            if let city = Self.cityNames[station.operatorID] { value.searchNames += [city + station.name] }
            metadata.stations[value.id] = value
        }
        for pattern in patterns {
            guard let line = line(pattern.lineID), let first = pattern.stationIDs.first.flatMap({ lookup[$0] }),
                  let last = pattern.stationIDs.last.flatMap({ lookup[$0] }) else { continue }
            var route = metadata.routes[pattern.id] ?? BusRoute(id: pattern.id, parentID: line.id, name: line.name,
                variantName: line.name, departure: first.name, destination: last.name)
            route.mode = line.mode; route.lineCode = line.code; route.lineColor = line.color; route.englishName = line.englishName
            if pattern.direction == "0" {
                route = BusRoute(id: pattern.id, parentID: line.id, name: line.name, variantName: first.name + "–" + last.name,
                    departure: first.name, destination: last.name, englishName: line.englishName,
                    englishVariantName: first.englishName + "–" + last.englishName,
                    englishDeparture: first.englishName, englishDestination: last.englishName,
                    mode: line.mode, lineCode: line.code, lineColor: line.color)
            }
            if let headsign = pattern.headsign {
                route = BusRoute(id: pattern.id, parentID: line.id, name: line.name, variantName: line.name,
                    departure: "逆行", destination: "順行", englishName: line.englishName, englishVariantName: line.englishName,
                    englishDeparture: "Counterclockwise", englishDestination: "Clockwise",
                    mode: line.mode, lineCode: line.code, lineColor: line.color)
                assert(route.destination(direction: pattern.direction) == headsign)
            }
            let color = ["BR":"棕線","R":"紅線","G":"綠線","O":"橘線","BL":"藍線","Y":"黃線","C":"輕軌","A":"機捷","V":"淡海","K":"安坑","MK":"貓纜"][line.code] ?? ""
            route.aliasName = (line.operatorID == "TYMC" ? "" : Self.cityNames[line.operatorID] ?? "") + color
            metadata.routes[route.id] = route
            if metadata.parents[route.parentID] == nil { metadata.parents[route.parentID] = route }
            var references = metadata.paths[route.id] ?? []
            for (index, id) in pattern.stationIDs.enumerated() {
                guard let station = lookup[id] else { continue }
                let stopID = "\(pattern.id):\(pattern.direction):\(id)"
                var stop = BusStop(id: stopID, routeID: line.id, stationID: id, name: station.name,
                    direction: pattern.direction, sequence: index, coordinate: pattern.stationCoordinates[index])
                stop.englishName = station.englishName; stop.mode = line.mode
                stop.serviceID = pattern.id
                metadata.stops[stop.id] = stop
                // A circle's two halves are the same trains: one row per direction, and never the end of a half.
                let known = pattern.headsign != nil && (index == pattern.stationIDs.count - 1 ||
                    metadata.stations[id]?.stopIDs.contains { metadata.stops[$0].map { $0.routeID == line.id && $0.direction == pattern.direction } ?? false } == true)
                if !known { metadata.stations[id]?.stopIDs.append(stop.id) }
                references.append(StopReference(stopID: stop.id, sequence: index))
            }
            metadata.paths[route.id] = references
            if pattern.coordinates.count >= 2 {
                let shape = RouteLine(coordinates: pattern.coordinates)
                metadata.directionalLines["sub:\(route.id):\(pattern.direction)"] = shape
                if let journey = RouteJourney.build(stops: metadata.orderedStops(routeID:route.id,direction:pattern.direction), line:shape, stations:metadata.stations) {
                    metadata.journeys["\(route.id):\(pattern.direction)"] = journey
                }
            }
        }
        metadata.buildIndexes()
    }
}

private extension Array {
    /// The first index whose element meets a condition that holds from some point of the ordered list on.
    func partitioningIndex(where meets: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high { let middle = (low + high) / 2; if meets(self[middle]) { high = middle } else { low = middle + 1 } }
        return low
    }
}

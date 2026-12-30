import Foundation

/// When Taipei's and New Taipei's buses leave their terminal, from the cities' own GetTimeTable (departures) and
/// GetSemiTimeTable (headways by time of day), refreshed with their other files.
/// GetRoute gives the first and last bus of a route; seven routes in ten say nothing there about the ones between.
/// Beside them GetSpecTimeTable has the next days' departures of some two hundred routes, one by one.
/// The planner took eight minutes for those, when half of them take over twenty to come (2026-12-23 07:46, 14,400 stops).
/// With the departures, the same stops were predicted to about four minutes on the way out.
public struct BusSchedules: Sendable {
    struct Day: Sendable {
        var departures = Set<Int>(), bands: [BusHeadwayBand] = []
        /// Departures on a day that also has headways are spelled as headways too, each stretch without a long break one
        /// band, so that both are read alike. Read as the whole timetable they gave errors of hours.
        var settled: (departures: [Int], bands: [BusHeadwayBand]) {
            let times = departures.sorted()
            guard !bands.isEmpty, !times.isEmpty else { return (times, bands.sorted { $0.first < $1.first }) }
            var found: [BusHeadwayBand] = [], start = 0
            for index in 1...times.count where index == times.count || times[index] - times[index - 1] > 120 {
                let part = Array(times[start..<index]), gaps = zip(part, part.dropFirst()).map { $1 - $0 }
                if let low = gaps.min(), let high = gaps.max(), !bands.contains(where: { $0.first <= part.last! && part[0] < $0.end }) {
                    found.append(BusHeadwayBand(first: part[0], end: part.last! + 1, headway: BusHeadway(lowerSeconds: Double(low * 60), upperSeconds: Double(high * 60))))
                }
                start = index
            }
            return ([], (bands + found).sorted { $0.first < $1.first })
        }
        /// `approach`: the ride before the first stop of a way back.
        func service(approach: Double) -> BusDayService {
            let later = Int((approach / 60).rounded()), own = settled
            let times = own.departures.map { $0 + later }
            let bands = own.bands.map { BusHeadwayBand(first: $0.first + later, end: $0.end + later, headway: $0.headway) }
            guard let first = times.first ?? bands.first?.first, let last = times.last ?? bands.map(\.end).max() else {
                var service = BusDayService(); service.rests = true; return service
            }
            var service = BusDayService(window: BusServiceWindow(firstMinute: first % 1_440, lastMinute: last % 1_440),
                headway: BusHeadway.envelope(bands.map(\.headway)), departures: Array(Set(times.map { $0 % 1_440 })))
            service.bands = bands; service.approachSeconds = approach
            return service
        }
    }
    /// What Taipei's operators have planned for the next few days, bus by bus (GetSpecTimeTable, rewritten daily). The
    /// trunk routes publish only headways otherwise. Every departure of the day is in it, so it stands for that day alone.
    private(set) var dated: [String: [Int: Set<Int>]] = [:]
    /// A variant's days from Sunday. A day left empty has no service.
    private(set) var variants: [String: [Day]] = [:]
    public init() {}
    public var isEmpty: Bool { variants.isEmpty }

    /// `DateValue` runs from 1, Sunday, to 7. Rows of `DateType` 1 are for single dates and none is current.
    private mutating func edit(_ row: [String: Any], _ change: (inout Day) -> Void) {
        guard FeedDecoder.text(row["DateType"]) == "0", let day = FeedDecoder.number(row["DateValue"]), (1...7).contains(day) else { return }
        let id = FeedDecoder.text(row["PathAttributeId"])
        guard !id.isEmpty else { return }
        change(&variants[id, default: Array(repeating: Day(), count: 7)][Int(day) - 1])
    }
    private static func minute(_ value: Any?) -> Int? {
        let text = FeedDecoder.text(value)
        guard text.count == 4, let clock = Int(text), clock % 100 < 60, clock / 100 <= 24 else { return nil }
        return clock / 100 * 60 + clock % 100
    }
    init(departures rows: [[String: Any]]) {
        for row in rows { if let minute = Self.minute(row["DepartureTime"]) { edit(row) { $0.departures.insert(minute % 1_440) } } }
    }
    init(headways rows: [[String: Any]]) {
        for row in rows {
            guard let start = Self.minute(row["StartTime"]), let end = Self.minute(row["EndTime"]),
                  let a = FeedDecoder.number(row["LongHeadway"]), let b = FeedDecoder.number(row["LowHeadway"]), min(a, b) > 0, max(a, b) <= 240 else { continue }
            let band = BusHeadwayBand(first: start, end: end > start ? end : end + 1_440, headway: BusHeadway(lowerSeconds: min(a, b) * 60, upperSeconds: max(a, b) * 60))
            edit(row) { if !$0.bands.contains(band) { $0.bands.append(band) } }
        }
    }
    init(dated tables: [[String: Any]]) {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX"); format.timeZone = TimeZone(identifier: "Asia/Taipei"); format.dateFormat = "yyyy-MM-dd"
        var days: [String: Int?] = [:]
        func number(_ text: String) -> Int? {
            if let known = days[text] { return known }
            let value = format.date(from: text).map(TaipeiClock.dayNumber); days[text] = value; return value
        }
        for table in tables {
            let id = FeedDecoder.text(table["subRouteID"])
            // The times are of the terminal the way out starts from, as in the other two files.
            guard !id.isEmpty, FeedDecoder.text(table["direction"]) != "1",
                  let trips = (table["timeTables"] as? [String: Any])?["timeTable"] as? [[String: Any]] else { continue }
            for trip in trips {
                guard let stop = ((trip["stopTimes"] as? [String: Any])?["stopTime"] as? [[String: Any]])?.first,
                      let minute = Self.minute(FeedDecoder.text(stop["departureTime"]).replacingOccurrences(of: ":", with: "")),
                      let special = (trip["specialDays"] as? [String: Any])?["specialDay"] as? [[String: Any]] else { continue }
                // Status 1 is a bus that runs.
                for entry in special where FeedDecoder.text(entry["serviceStatus"]) == "1" {
                    for day in (entry["dates"] as? [String: Any])?["date"] as? [String] ?? [] { if let day = number(day) { dated[id, default: [:]][day, default: []].insert(minute % 1_440) } }
                }
            }
        }
    }
    mutating func add(_ other: BusSchedules) {
        dated.merge(other.dated) { a, _ in a }
        for (id, days) in other.variants {
            guard let own = variants[id] else { variants[id] = days; continue }
            variants[id] = zip(own, days).map { a, b in Day(departures: a.departures.union(b.departures), bands: a.bands + b.bands) }
        }
    }
}

extension TransitMetadata {
    /// Gives the routes the departures read with them. The time is of the terminal: the first stop of the way out, or of
    /// the only way there is. The way back starts when the way out has been ridden, so call it once the official travel
    /// times are set.
    public mutating func applySchedules() {
        guard !schedules.isEmpty else { return }
        // A plain weekday noon; the hour changes a whole ride by a few minutes.
        let noon = ISO8601DateFormatter().date(from: "2026-12-23T12:00:00+08:00")!
        for (id, days) in schedules.variants {
            guard let route = routes[id], route.mode == .bus else { continue }
            func plan(_ approach: Double) -> BusServicePlan {
                var plan = BusServicePlan(week: days.map { $0.service(approach: approach) })
                plan.dated = (schedules.dated[id] ?? [:]).mapValues { BusSchedules.Day(departures: $0).service(approach: approach) }
                return plan
            }
            let out = orderedStops(routeID: id, direction: "0")
            let own = out.isEmpty ? "1" : "0"
            routes[id]?.servicePlans[own] = plan(0)
            if let end = out.last, orderedStops(routeID: id, direction: "1").count > 1 {
                let back = plan(secondsAlong(route, to: end, at: noon))
                routes[id]?.servicePlans["1"] = back
            }
        }
        // What those cities name beside them is no other bus. Half a route as its vehicles report it (「南京幹線去程半」) is
        // left to the whole one. A bus by appointment or of the flower season runs only when the live feed says so.
        func calls(_ id: String) -> Set<String> { Set(["0", "1"].flatMap { orderedStops(routeID: id, direction: $0) }.map(\.stationID)) }
        var families: [String: Set<String>] = [:]
        let sources = Set(schedules.variants.keys.compactMap { routes[$0]?.source })
        let silent = routes.values.filter { $0.mode == .bus && schedules.variants[$0.id] == nil && sources.contains($0.source) }, wanted = Set(silent.map(\.parentID))
        for route in routes.values where wanted.contains(route.parentID) && schedules.variants[route.id] != nil {
            families[route.parentID, default: []].formUnion(calls(route.id))
        }
        for route in silent {
            if let family = families[route.parentID] { if calls(route.id).isSubset(of: family) { routes[route.id]?.isPartial = true } }
            else {
                var service = BusDayService(); service.rests = true
                for direction in ["0", "1"] { routes[route.id]?.servicePlans[direction] = BusServicePlan(weekday: service, holiday: service) }
            }
        }
        schedules = BusSchedules()
    }
}

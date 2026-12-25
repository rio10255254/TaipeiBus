import Foundation

/// When Taipei's and New Taipei's buses leave their terminal, from TDX's schedules (ios/release/build-bus-schedules.py).
/// The cities' own feeds give the first and last bus of a route; seven routes in ten say nothing about the ones between.
/// The planner took eight minutes for those, when half of them take over twenty to come (2026-12-23 07:46, 14,400 stops).
/// With the departures, the same stops were predicted to about four minutes on the way out.
public struct BusSchedules: Sendable {
    private struct Document: Decodable { let schema: Int; let updated: String; let silent: [String]; let variants: [String: Variant] }
    /// `[direction, [[days, "360 5 6 6", [[from, to, shortest, longest], ...]], ...]]`
    struct Variant: Decodable, Sendable {
        struct Day: Decodable, Sendable {
            let days: Int, departures: [Int], bands: [BusHeadwayBand]
            init(from decoder: Decoder) throws {
                var row = try decoder.unkeyedContainer()
                days = try row.decode(Int.self)
                var minute = 0
                departures = try row.decode(String.self).split(separator: " ").compactMap { Int($0) }.map { minute += $0; return minute }
                bands = try row.decode([[Int]].self).compactMap { value in
                    guard value.count == 4, value[0] >= 0, value[1] > value[0], value[1] <= 2_880, value[2] > 0, value[3] >= value[2] else { return nil }
                    return BusHeadwayBand(first: value[0], end: value[1], headway: BusHeadway(lowerSeconds: Double(value[2] * 60), upperSeconds: Double(value[3] * 60)))
                }
            }
        }
        let direction: Int, days: [Day]
        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            direction = try row.decode(Int.self); days = try row.decode([Day].self)
        }
        /// Sunday first. A day without an entry has no service. `approach`: the ride before the first stop of a way back.
        func week(approach: Double) -> [BusDayService] {
            let later = Int((approach / 60).rounded())
            return (0..<7).map { index in
                guard let day = days.first(where: { $0.days & (1 << index) != 0 }), !day.departures.isEmpty || !day.bands.isEmpty else {
                    var service = BusDayService(); service.rests = true; return service
                }
                let departures = day.departures.map { $0 + later }
                let bands = day.bands.map { BusHeadwayBand(first: $0.first + later, end: $0.end + later, headway: $0.headway) }
                let first = departures.first ?? bands.map(\.first).min()!, last = departures.last ?? bands.map(\.end).max()!
                var service = BusDayService(window: BusServiceWindow(firstMinute: first % 1_440, lastMinute: last % 1_440),
                    headway: BusHeadway.envelope(bands.map(\.headway)), departures: Array(Set(departures.map { $0 % 1_440 })))
                service.bands = bands; service.approachSeconds = approach
                return service
            }
        }
    }
    let variants: [String: Variant]
    /// Variants the cities name but publish no service for.
    let silent: [String]
    public let updated: String
    public init() { variants = [:]; silent = []; updated = "" }
    public init(data: Data) throws {
        guard data.count <= 4 * 1_024 * 1_024 else { throw FeedError.invalid("Bus schedule size") }
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.schema == 1, document.variants.count <= 10_000 else { throw FeedError.invalid("Bus schedule schema") }
        variants = document.variants.filter { (0...1).contains($0.value.direction) }
        silent = document.silent; updated = document.updated
    }
}

extension TransitMetadata {
    /// Gives every route in `schedules` its departures. A bus that goes out and back is published once, from the
    /// terminal, so the way back starts when the way out has been ridden.
    public mutating func apply(_ schedules: BusSchedules) {
        // A plain weekday noon; the hour changes a whole ride by a few minutes.
        let noon = ISO8601DateFormatter().date(from: "2026-12-23T12:00:00+08:00")!
        for (id, variant) in schedules.variants {
            guard let route = routes[id], route.mode == .bus else { continue }
            func plan(_ approach: Double) -> BusServicePlan { BusServicePlan(week: variant.week(approach: approach)) }
            let own = String(variant.direction)
            var plans = [own: plan(0)]
            if own == "0", let end = orderedStops(routeID: id, direction: "0").last, orderedStops(routeID: id, direction: "1").count > 1 {
                plans["1"] = plan(secondsAlong(route, to: end, at: noon))
            }
            routes[id]?.servicePlans.merge(plans) { _, new in new }
        }
        // What the cities name beside those is no other bus. Half a route as its vehicles report it (「南京幹線去程半」) is
        // left to the whole one. A bus by appointment or of the flower season runs only when the live feed says so.
        func calls(_ id: String) -> Set<String> { Set(["0", "1"].flatMap { orderedStops(routeID: id, direction: $0) }.map(\.stationID)) }
        var families: [String: Set<String>] = [:]
        let silent = Set(schedules.silent), wanted = Set(silent.compactMap { routes[$0]?.parentID })
        for route in routes.values where wanted.contains(route.parentID) && schedules.variants[route.id] != nil {
            families[route.parentID, default: []].formUnion(calls(route.id))
        }
        for id in silent {
            guard let route = routes[id], route.mode == .bus else { continue }
            if let family = families[route.parentID] { if calls(id).isSubset(of: family) { routes[id]?.isPartial = true } }
            else {
                var service = BusDayService(); service.rests = true
                for direction in ["0", "1"] { routes[id]?.servicePlans[direction] = BusServicePlan(weekday: service, holiday: service) }
            }
        }
    }
}

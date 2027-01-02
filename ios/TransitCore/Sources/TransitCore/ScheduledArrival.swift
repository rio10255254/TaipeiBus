import Foundation

/// The next bus at a stop as its timetable has it, for cities whose buses the app has no live times for.
/// Published times are for the first stop; the ride from there is estimated, so every other time is 「約」.
/// A wait of an hour or more is said as the time of day: nobody turns 「161 分鐘」 into when to leave.
public enum WaitClock {
    public static let threshold: Double = 3_600
    /// 「05:30」 in Taiwan, `seconds` after `date`; nil while minutes still say it better.
    public static func label(after seconds: Double, at date: Date) -> String? {
        guard seconds >= threshold, seconds.isFinite else { return nil }
        return label(date.addingTimeInterval(seconds))
    }
    static func label(_ date: Date) -> String {
        let minute = Int((BusServiceWindow.secondsOfDay(at: date) / 60).rounded(.down))
        return String(format: "%02d:%02d", minute / 60, minute % 60)
    }
}

public struct ScheduledArrival: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The next one, `exact` at the first stop.
        case next(exact: Bool)
        case every(BusHeadway)
        /// Not before the first bus of the day, at this stop.
        case opens
        case closed, resting
    }
    public let kind: Kind
    /// Until the next bus, where the timetable says when it leaves.
    public let seconds: Double?
    public let at: Date?

    public var label: String {
        switch kind {
        case .closed: return AppText.text("末班已過")
        case .resting: return AppText.text("今日未營運")
        case .every(let headway):
            let lower = Int((headway.lowerSeconds / 60).rounded()), upper = Int((headway.upperSeconds / 60).rounded())
            return lower == upper ? AppText.text("每 %@ 分一班", upper) : AppText.text("每 %@–%@ 分一班", lower, upper)
        case .opens: return AppText.text("首班約 %@", clock)
        case .next(let exact):
            guard let seconds else { return AppText.text("暫無預估") }
            if seconds >= 3_600 { return exact ? clock : AppText.text("約 %@", clock) }
            if seconds < 60 { return AppText.text("1 分鐘內") }
            return exact ? AppText.text("%@ 分鐘", Int(seconds / 60)) : AppText.text("約 %@ 分", Int((seconds / 60).rounded()))
        }
    }
    private var clock: String {
        at.map(WaitClock.label) ?? ""
    }
}

extension TransitMetadata {
    /// Whether this route is known only by its timetable.
    public func isTimetabled(_ route: BusRoute) -> Bool { RegionCatalog.shared.sources[route.source]?.kind == .timetable }

    /// What the timetable says of a stop; nil where buses report themselves, or where `live` has word of this one.
    public func scheduledArrival(_ stop: BusStop, at date: Date, unless live: EstimateFeed? = nil) -> ScheduledArrival? {
        if live?.value(routeID: stop.routeID, stopID: stop.id, at: date) != nil { return nil }
        guard stop.mode == .bus, let route = routes[stop.routeID], isTimetabled(route),
              let service = route.servicePlans[stop.direction]?.service(at: date) else { return nil }
        if service.rests { return ScheduledArrival(kind: .resting, seconds: nil, at: nil) }
        let offset = secondsAlong(route, to: stop, at: date), now = BusServiceWindow.secondsOfDay(at: date)
        func after(_ seconds: Double, _ kind: ScheduledArrival.Kind) -> ScheduledArrival {
            ScheduledArrival(kind: kind, seconds: seconds, at: date.addingTimeInterval(seconds))
        }
        if !service.departures.isEmpty {
            // One that left before midnight may still be on its way.
            let times = service.departures.map { Double($0 * 60) + offset - now }
            if let next = (times + times.map { $0 - 86_400 }).filter({ $0 >= 0 }).min() { return after(next, .next(exact: offset == 0)) }
            return ScheduledArrival(kind: .closed, seconds: nil, at: nil)
        }
        guard let headway = service.headway else { return nil }
        if let window = service.window {
            if service.closedFor(secondsOfDay: now, offset: offset) != nil, now > Double(window.lastMinute * 60) {
                return ScheduledArrival(kind: .closed, seconds: nil, at: nil)
            }
            let opening = Double(window.firstMinute * 60) + offset - now
            if window.firstMinute < window.lastMinute, opening > headway.upperSeconds { return ScheduledArrival(kind: .opens, seconds: nil, at: date.addingTimeInterval(opening)) }
        }
        return ScheduledArrival(kind: .every(headway), seconds: nil, at: nil)
    }

    /// The ride from the first stop, by the rule the planner uses: the timetable's own times, else the city's pace.
    func secondsAlong(_ route: BusRoute, to stop: BusStop, at date: Date) -> Double {
        let stops = orderedStops(routeID: route.id, direction: stop.direction)
        guard let index = stops.firstIndex(where: { $0.id == stop.id }), index > 0 else { return 0 }
        let anchors = Dictionary((journey(routeID: route.id, direction: stop.direction)?.anchors ?? []).map { ($0.stop.id, $0.match.along) },
                                 uniquingKeysWith: { a, _ in a })
        let tuning = ForecastTuning.current
        return (1...index).reduce(0) { sum, i in
            sum + (TravelTimeModel.segment(route: route, meters: TravelTimeModel.meters(from: stops[i - 1], to: stops[i], along: anchors),
                scheduled: TravelTimeModel.scheduled(from: stops[i - 1], to: stops[i]), pace: .city, travellingAt: date.addingTimeInterval(sum), tuning: tuning)?.seconds ?? 0)
        }
    }

    /// A ride put together outside the planner, with what its waits are worked out from: how long the bus takes from
    /// its first stop to this one, and over the whole route. Without them a bus seems to be here when it leaves there.
    public func timed(_ ride: TransitRide, at date: Date) -> TransitRide {
        guard ride.route.mode == .bus else { return ride }
        var ride = ride
        ride.boardingOffsetSeconds = secondsAlong(ride.route, to: ride.boarding, at: date)
        if let last = orderedStops(routeID: ride.route.id, direction: ride.direction).last { ride.fullRouteSeconds = secondsAlong(ride.route, to: last, at: date) }
        return ride
    }
}

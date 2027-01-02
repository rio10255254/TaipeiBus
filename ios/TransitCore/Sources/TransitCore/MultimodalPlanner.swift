import Foundation

/// Round-based transit search. Each round adds one actual operating pattern;
/// shared station names never splice trains or buses into a fictitious direct service.
public struct MultimodalPlanner: Sendable {
    /// A class, so the search's many reads of a pattern share it instead of copying its arrays.
    private final class Pattern: Sendable {
        let route: BusRoute
        let direction: String
        let stops: [BusStop]
        let cumulative: [Double]
        let dwell: [Double]
        let windows: [BusServiceWindow?]
        /// Rail segments: run plus dwell. Bus segments: the road distance, timed by the shared rule.
        let fallback: [Double]
        let meters: [Double]
        /// Per bus segment, the source `timed` used, so the current estimates replace only paced segments.
        let sources: [TravelTimeModel.Source]
        /// Points on the way where no bus stops: nobody gets on or off there.
        let markers: Set<Int>
        init(route: BusRoute, direction: String, stops: [BusStop], cumulative: [Double], dwell: [Double],
             windows: [BusServiceWindow?], fallback: [Double], meters: [Double], sources: [TravelTimeModel.Source] = []) {
            markers = Set(stops.indices.filter { stops[$0].isMarker })
            self.route = route; self.direction = direction; self.stops = stops; self.cumulative = cumulative; self.dwell = dwell
            self.windows = windows; self.fallback = fallback; self.meters = meters; self.sources = sources
        }
        /// Bus times for the query hour by the shared rule (TravelTimeModel).
        func timed(_ times: OfficialTravelTimes, at date: Date, tuning: ForecastTuning) -> Pattern {
            guard route.mode == .bus else { return self }
            var values = [0.0], used: [TravelTimeModel.Source] = []
            for index in 1..<stops.count {
                let from = stops[index - 1].id, to = stops[index].id
                let segment = TravelTimeModel.segment(route: route, meters: meters[index - 1],
                    official: { times.seconds(route: route.parentID, subroute: route.id, direction: direction,
                        from: from, to: to, travellingAt: date, observedAt: date) },
                    scheduled: TravelTimeModel.scheduled(from: stops[index - 1], to: stops[index]), pace: .city, travellingAt: date, tuning: tuning)
                values.append(values.last! + (segment?.seconds ?? 0)); used.append(segment?.source ?? .cityPace)
            }
            return Pattern(route: route, direction: direction, stops: stops, cumulative: values, dwell: dwell,
                windows: windows, fallback: fallback, meters: meters, sources: used)
        }
        /// For a trip leaving now: paced segments retimed from the current arrival estimates, which the
        /// shared rule ranks after the official profile and before any pace.
        func live(_ estimates: EstimateFeed) -> Pattern {
            guard route.mode == .bus, sources.count == stops.count - 1, sources.contains(.cityPace) else { return self }
            var values = [0.0], used = sources, changed = false
            for index in 1..<stops.count {
                var seconds = cumulative[index] - cumulative[index - 1]
                if sources[index - 1] == .cityPace, let current = TravelTimeModel.estimated(estimates, parentRouteID: route.parentID,
                                                                                          from: stops[index - 1].id, to: stops[index].id) {
                    seconds = current; used[index - 1] = .officialEstimates; changed = true
                }
                values.append(values.last! + seconds)
            }
            return changed ? Pattern(route: route, direction: direction, stops: stops, cumulative: values, dwell: dwell,
                windows: windows, fallback: fallback, meters: meters, sources: used) : self
        }
    }
    /// Bus times for the most recent query hour; a planner lives up to a day, across peaks.
    private final class TimingCache: @unchecked Sendable {
        let lock = NSLock()
        var key = ""
        var patterns: [Pattern] = []
        var liveKey = ""
        var livePatterns: [Pattern] = []
    }
    private struct Segment: Sendable { let pattern: Int; let first: Int; let last: Int }
    /// Every change on foot by station number, for the search that joins any rides (`anyRides`).
    private struct Walkway: Sendable { let node: Int; let distance: Double; let seconds: Double; let indoors: Bool }
    private struct Link: Sendable { let id: String; let distance: Double; let seconds: Double; let internalWalk: Bool }
    /// A class, so pools and candidates share a label instead of copying its arrays. A label is
    /// only changed while it is being made, before any pool or other thread can see it.
    private final class Label: @unchecked Sendable {
        let segments: [Segment]
        let access: Double
        let distances: [Double]
        let transferSeconds: [Double]
        let elapsed: Double
        let walking: Double
        let cost: Double
        let lastStation: String
        let hasRail: Bool
        let family: String
        init(segments: [Segment], access: Double, distances: [Double], transferSeconds: [Double], elapsed: Double,
             walking: Double, cost: Double, lastStation: String, hasRail: Bool, family: String) {
            self.segments = segments; self.access = access; self.distances = distances; self.transferSeconds = transferSeconds
            self.elapsed = elapsed; self.walking = walking; self.cost = cost; self.lastStation = lastStation
            self.hasRail = hasRail; self.family = family
        }
        var bikes: [Int: BikeConnection] = [:]
        var supplyRisk: Double = 0
        var lastWalk: Double = 0
        var internalWalk = false
        var previousSpread: Double = 0
        var unknownWaits = 0
        var bikeMask: Int { bikes.keys.reduce(0) { $0 | (1 << $1) } }
    }
    private struct Candidate {
        let label: Label
        let egress: Double
        let score: Double
        var bike: BikeConnection? = nil
        var supplyRisk: Double = 0
    }
    private let metadata: TransitMetadata
    private let patterns: [Pattern]
    private let links: [String: [Link]]
    private let stationStops: [String: BusStop]
    private let busPlanner: TripPlanner
    private let timing = TimingCache()
    /// Stations by number, the numbers each pattern calls at, and the walkways between them.
    private let nodes: [BusStop]
    private let calls: [[Int]]
    private let walkways: [[Walkway]]

    public init(metadata: TransitMetadata) {
        self.metadata = metadata; busPlanner = TripPlanner(metadata: metadata)
        var patterns: [Pattern] = [], stationStops: [String: BusStop] = [:]
        let tuning = ForecastTuning.current
        for route in metadata.routes.values.sorted(by: { $0.id < $1.id }) {
            guard !route.isPartial, !route.name.contains("觀光巴士"), !route.name.hasPrefix("懷恩專車") else { continue }
            for direction in ["0", "1"] {
                let stops = metadata.orderedStops(routeID: route.id, direction: direction)
                guard stops.count > 1 else { continue }
                var cumulative = [0.0], fallback: [Double] = [], meters: [Double] = []
                let railPattern = route.mode != .bus ? metadata.metro.pattern(route.id, direction: direction) : nil
                let anchors = Dictionary((metadata.journey(routeID: route.id, direction: direction)?.anchors ?? [])
                    .map { ($0.stop.id, $0.match.along) }, uniquingKeysWith: { a, _ in a })
                for index in 1..<stops.count {
                    let a = stops[index - 1], b = stops[index]
                    let rail = route.mode != .bus ? metadata.metro.ridingSeconds(routeID: route.id, direction: direction, from: a.stationID, to: b.stationID) : nil
                    let distance = TravelTimeModel.meters(from: a, to: b, along: anchors)
                    let dwell = index > 1 && railPattern?.dwellSeconds.indices.contains(index - 1) == true ? railPattern!.dwellSeconds[index - 1] : 0
                    meters.append(distance)
                    fallback.append((rail ?? TravelTimeModel.cityPace(meters: distance, route: route, tuning: tuning)) + dwell)
                    cumulative.append(cumulative.last! + fallback.last!)
                }
                let windows = route.mode != .bus ? stops.map { metadata.metro.boardingWindow(routeID: route.id, direction: direction, stationID: $0.stationID) } : []
                patterns.append(Pattern(route: route, direction: direction, stops: stops, cumulative: cumulative,
                    dwell: railPattern?.dwellSeconds ?? [], windows: windows, fallback: fallback, meters: meters))
                for stop in stops { stationStops[stop.stationID] = stop }
            }
        }
        self.patterns = patterns; self.stationStops = stationStops
        // Indexed cells keep construction linear for a full city bus catalog.
        func cell(_ c: Coordinate) -> String { "\(Int(floor(c.longitude / 0.003))):\(Int(floor(c.latitude / 0.003)))" }
        let grid = Dictionary(grouping: stationStops.values, by: { cell($0.coordinate) })
        var links: [String: [Link]] = [:]
        let ids = stationStops.keys.sorted(), number = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
        var walkways = [[Walkway]](repeating: [], count: ids.count)
        for (id, stop) in stationStops {
            let x = Int(floor(stop.coordinate.longitude / 0.003)), y = Int(floor(stop.coordinate.latitude / 0.003))
            let platformWalk = metadata.metro.transfers.first { $0.from == id && $0.to == id }?.seconds ?? 60
            var further: [Walkway] = []
            var adjacent = [Link(id: id, distance: 0, seconds: stop.mode == .bus ? 0 : platformWalk, internalWalk: stop.mode != .bus)]
            for dx in -2...2 { for dy in -2...2 {
                for other in grid["\(x + dx):\(y + dy)"] ?? [] where other.stationID != id {
                    if stop.mode != .bus && other.mode != .bus { continue }
                    let from = stop.mode == .bus ? stop.coordinate : metadata.metro.nearestExit(stationID: id, to: other.coordinate)?.coordinate ?? stop.coordinate
                    let to = other.mode == .bus ? other.coordinate : metadata.metro.nearestExit(stationID: other.stationID, to: from)?.coordinate ?? other.coordinate
                    let distance = from.distance(to: to)
                    let maximum = stop.mode == .bus && other.mode == .bus ? 220.0 : 450.0
                    let stationAccess = (stop.mode != .bus ? 120.0 : 0) + (other.mode != .bus ? 120.0 : 0)
                    if distance > maximum, distance <= 320 {
                        further.append(Walkway(node: number[other.stationID]!, distance: distance, seconds: distance * 1.25 / 1.2, indoors: false))
                    }
                    if distance <= maximum {
                        adjacent.append(Link(id: other.stationID, distance: distance, seconds: distance * 1.25 / 1.2 + stationAccess, internalWalk: false))
                    }
                }
            } }
            for official in metadata.metro.transfers where official.from == id && official.to != id {
                guard let other = stationStops[official.to] else { continue }
                adjacent.append(Link(id: official.to, distance: official.external ? stop.coordinate.distance(to: other.coordinate) : 0,
                    seconds: official.seconds, internalWalk: !official.external))
            }
            links[id] = adjacent.sorted { $0.seconds == $1.seconds ? $0.id < $1.id : $0.seconds < $1.seconds }
            walkways[number[id]!] = links[id]!.map { Walkway(node: number[$0.id]!, distance: $0.distance, seconds: $0.seconds, indoors: $0.internalWalk) }
                + further.sorted { $0.seconds == $1.seconds ? $0.node < $1.node : $0.seconds < $1.seconds }
        }
        self.links = links; self.walkways = walkways
        nodes = ids.map { stationStops[$0]! }
        calls = patterns.map { pattern in pattern.stops.map { number[$0.stationID]! } }
    }

    private func ride(_ segment: Segment, patterns: [Pattern], at date: Date) -> TransitRide {
        let p = patterns[segment.pattern], stops = Array(p.stops[segment.first...segment.last])
        var coordinates: [Coordinate] = []
        if let line = metadata.line(p.route.id, direction: p.direction),
           let journey = metadata.journey(routeID: p.route.id, direction: p.direction),
           let from = journey.anchors.first(where: { $0.stop.id == stops[0].id }),
           let to = journey.anchors.first(where: { $0.stop.id == stops.last!.id }) {
            coordinates = line.slice(from: from.match, to: to.match)
        }
        return TransitRide(route: p.route, direction: p.direction, stops: stops, coordinates: coordinates,
            fullRouteSeconds: p.cumulative.last ?? 0, boardingOffsetSeconds: p.cumulative[segment.first],
            railService: p.route.mode != .bus ? metadata.metro.combinedService(routeID: p.route.id, direction: p.direction,
                from: stops[0].stationID, to: stops.last!.stationID, at: date) : nil,
            boardingAccessSeconds: p.route.mode != .bus ? 120 : 0, alightingAccessSeconds: p.route.mode != .bus ? 90 : 0)
    }
    private static func seconds(_ segment: Segment, patterns: [Pattern]) -> Double {
        let p = patterns[segment.pattern], dwell = segment.first > 0 && p.dwell.indices.contains(segment.first) ? p.dwell[segment.first] : 0
        return p.cumulative[segment.last] - p.cumulative[segment.first] - dwell
    }

    /// One way of reaching a station after some rides, for `anyRides`. A class, so the pools share it.
    private final class Reach {
        let elapsed: Double, cost: Double, foot: Double, node: Int, previous: Reach?
        /// The ride that led here, or nil for a walk of `distance`.
        let segment: Segment?, distance: Double, seconds: Double
        init(elapsed: Double, cost: Double, foot: Double = 0, node: Int, previous: Reach?, segment: Segment? = nil, distance: Double = 0, seconds: Double = 0) {
            self.elapsed = elapsed; self.cost = cost; self.foot = foot; self.node = node; self.previous = previous
            self.segment = segment; self.distance = distance; self.seconds = seconds
        }
    }
    final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func cancel() { lock.lock(); value = true; lock.unlock() }
    }
    /// Up to four rides on foot in between, whichever they are: three buses in a row out in the hills, or two and then
    /// the metro, which the bus planner (one change) and the search around the metro (one bus on either side) leave out.
    /// It keeps only what is quickest or least trouble at every station, so it finds those trips, not every platform
    /// from which to make them; the other two do that.
    private func anyRides(from origin: Coordinate, to destination: Coordinate, maximumWalk: Double, patterns: [Pattern],
                          preferences: LiveSettings.Planning, estimates: EstimateFeed, at date: Date, cancellation: Cancellation) -> [TransitTrip] {
        let walkCost = 1 + max(0, preferences.walkingWeight - 1 + 0.35), waitCost = preferences.waitingWeight, change = preferences.effectiveTransferPenaltySeconds
        let secondsOfDay = BusServiceWindow.secondsOfDay(at: date)
        // A stop a little further off counts too, at the price of the walk: with a hard limit, moving the start by one
        // street could change the answer by half an hour.
        let maximumWalk = maximumWalk * 1.4
        func street(_ stop: BusStop, _ place: Coordinate) -> Double {
            let direct = stop.coordinate.distance(to: place)
            guard direct <= maximumWalk + 600 else { return direct }
            guard stop.mode != .bus else { return stop.coordinate.distanceOnFoot(to: place) }
            return (metadata.metro.nearestExit(stationID: stop.stationID, to: place)?.coordinate ?? stop.coordinate).distanceOnFoot(to: place)
        }
        func add(_ value: Reach, to pool: inout [Reach], keeping limit: Int) {
            if pool.contains(where: { $0.elapsed <= value.elapsed && $0.cost <= value.cost }) { return }
            pool.removeAll { value.elapsed <= $0.elapsed && value.cost <= $0.cost }
            pool.append(value)
            // Along the trade-off between time and trouble the ends stay, the middle goes.
            if pool.count > limit { pool.sort { $0.cost < $1.cost }; pool.remove(at: pool.count / 2) }
        }
        var reached = [[Reach]](repeating: [], count: nodes.count), egress = [Double?](repeating: nil, count: nodes.count)
        for (index, stop) in nodes.enumerated() {
            let access = street(stop, origin), leaving = street(stop, destination)
            if access <= maximumWalk {
                let walk = access * 1.25 / 1.2 + (stop.mode != .bus ? 120 : 0)
                reached[index] = [Reach(elapsed: walk, cost: walk * walkCost, foot: walk, node: index, previous: nil, distance: access, seconds: walk)]
            }
            if leaving <= maximumWalk { egress[index] = leaving }
        }
        guard egress.contains(where: { $0 != nil }) else { return [] }
        let minimumWaits = patterns.map { $0.route.minimumServiceWait(direction: $0.direction, at: date, fullRouteSeconds: $0.cumulative.last ?? 0) }
        var services: [Int: BusDayService] = [:]
        func service(_ index: Int, _ stop: Int, ready: Double) -> BusDayService {
            let pattern = patterns[index], rail = pattern.route.mode != .bus
            let key = (index * 512 + (rail ? stop : 0)) * 64 + min(63, Int(ready / 300))
            if let value = services[key] { return value }
            let time = date.addingTimeInterval(ready)
            let value = rail ? metadata.metro.combinedService(routeID: pattern.route.id, direction: pattern.direction, from: pattern.stops[stop].stationID, at: time)
                : pattern.route.servicePlans[pattern.direction]?.service(at: time)
            services[key] = value ?? .init(); return value ?? .init()
        }
        let rare = !TripRanking.Night.late(at: date)
        var quickest = Double.infinity, easiest = Double.infinity
        var ways: [[Int]: Reach] = [:]
        /// The best of every chain of rides, not only the quickest of all: the final timing may find that one's change too tight.
        func arrive(_ value: Reach) {
            var chain: [Int] = [], step = value.previous
            while let reach = step { if let segment = reach.segment { chain.append(segment.pattern) }; step = reach.previous }
            if let known = ways[chain], known.cost <= value.cost { return }
            ways[chain] = value
        }
        for round in 0..<4 {
            var next = [[Reach]](repeating: [], count: nodes.count)
            for (index, pattern) in patterns.enumerated() {
                if index % 64 == 0, cancellation.isCancelled { return [] }
                let calls = calls[index], rail = pattern.route.mode != .bus
                // Aboard: when and at what cost the ride would have begun at the first stop.
                var aboard: [(from: Reach, stop: Int, elapsed: Double, cost: Double)] = []
                for stop in calls.indices where !pattern.markers.contains(stop) {
                    let run = pattern.cumulative[stop]
                    for ride in aboard where pattern.stops[stop].alights {
                        let elapsed = ride.elapsed + run, cost = ride.cost + run
                        if elapsed > quickest + 1_200, cost > easiest + 900 { continue }
                        if next[calls[stop]].contains(where: { $0.elapsed <= elapsed && $0.cost <= cost }) { continue }
                        add(Reach(elapsed: elapsed, cost: cost, node: calls[stop], previous: ride.from,
                            segment: Segment(pattern: index, first: ride.stop, last: stop)), to: &next[calls[stop]], keeping: 8)
                    }
                    guard stop < calls.count - 1, pattern.stops[stop].boards else { continue }
                    for from in reached[calls[stop]] {
                        if from.elapsed > quickest + 900, from.cost > easiest + 600 { continue }
                        let last = from.previous?.segment.map { patterns[$0.pattern].route }
                        if let last, last.parentID == pattern.route.parentID { continue }
                        let service = service(index, stop, ready: from.elapsed)
                        let official = estimates.value(routeID: pattern.route.parentID, stopID: pattern.stops[stop].id, at: date) ?? (service.rests ? -4 : nil)
                        if let official, official < -1 { continue }
                        if rail, official == nil, service.headway == nil { continue }
                        // As careful as the final timing: a long bus ride may run late, and a rare bus missed by a minute costs hours.
                        let ridden = from.previous?.segment.map { Self.seconds($0, patterns: patterns) } ?? 0
                        let evidence = last?.mode == .bus ? RidingTimeEstimate.Evidence.officialProfile : .railProfile
                        let buffer = ConnectionTiming.buffer(first: round == 0, walking: from.foot, from: last?.mode, to: pattern.route.mode,
                                                             previousSpread: ridden * evidence.spreadFraction)
                        let wait = BoardingTime.wait(official: official, readyAt: from.elapsed, buffer: buffer, service: service, secondsOfDay: secondsOfDay,
                            boardingOffset: run, minimumServiceWait: minimumWaits[index])
                        // Nobody needs three buses to find out that one of them only comes tonight.
                        // By day in the hills, though, a published bus hours on may be the only way there: the rider sets out later.
                        guard wait.seconds < TripRanking.longWait || (rare && !rail && wait.evidence == .timetable && wait.seconds <= 14_400
                                                                      && from.elapsed + wait.seconds < quickest) else { continue }
                        if rail, wait.evidence != .official {
                            guard pattern.windows.indices.contains(stop), let window = pattern.windows[stop] else { continue }
                            let time = (secondsOfDay + from.elapsed + wait.seconds).truncatingRemainder(dividingBy: 86_400)
                            let first = Double(window.firstMinute * 60), last = Double(window.lastMinute * 60)
                            if first <= last ? time < first || time > last : time < first && time > last { continue }
                        }
                        let dwell = stop > 0 && pattern.dwell.indices.contains(stop) ? pattern.dwell[stop] : 0
                        let elapsed = from.elapsed + wait.seconds - run - dwell
                        let cost = from.cost + wait.seconds * waitCost + (wait.evidence == .unknown ? 180 : 0) + (round > 0 ? change : 0) - run - dwell
                        if aboard.contains(where: { $0.elapsed <= elapsed && $0.cost <= cost }) { continue }
                        aboard.removeAll { elapsed <= $0.elapsed && cost <= $0.cost }
                        aboard.append((from, stop, elapsed, cost))
                        if aboard.count > 5 { aboard.sort { $0.cost < $1.cost }; aboard.remove(at: 2) }
                    }
                }
            }
            reached = [[Reach]](repeating: [], count: nodes.count)
            for index in nodes.indices { for from in next[index] {
                if let distance = egress[index] {
                    let walk = distance * 1.25 / 1.2 + (nodes[index].mode != .bus ? 90 : 0)
                    arrive(Reach(elapsed: from.elapsed + walk, cost: from.cost + walk * walkCost, node: index, previous: from, distance: distance, seconds: walk))
                    quickest = min(quickest, from.elapsed + walk); easiest = min(easiest, from.cost + walk * walkCost)
                }
                guard round < 3 else { continue }
                for way in walkways[index] {
                    add(Reach(elapsed: from.elapsed + way.seconds, cost: from.cost + way.seconds * walkCost, foot: way.seconds, node: way.node, previous: from,
                              distance: way.distance, seconds: way.seconds), to: &reached[way.node], keeping: 6)
                }
            } }
        }
        var arrivals = Array(ways.values.sorted { $0.cost < $1.cost }.prefix(24))
        // Among them the quickest too, when it is more trouble than two dozen others.
        if let first = ways.values.min(by: { $0.elapsed < $1.elapsed }), !arrivals.contains(where: { $0 === first }) { arrivals.append(first) }
        var known = Set<[Int]>()
        return arrivals.compactMap { arrival in
            var segments: [Segment] = [], distances: [Double] = [], seconds: [Double] = [], access = 0.0, step = arrival.previous
            while let value = step {
                if let segment = value.segment { segments.insert(segment, at: 0) }
                else if value.previous == nil { access = value.distance }
                else { distances.insert(value.distance, at: 0); seconds.insert(value.seconds, at: 0) }
                step = value.previous
            }
            // Out one way only to come back on a bus that calls where the rider stood: they wait for it there.
            var index = 0
            while index < segments.count - 1 {
                let on = segments[index + 1], stood = calls[segments[index].pattern][segments[index].first]
                if on.last > on.first + 1, let call = (on.first + 1..<on.last).last(where: {
                    calls[on.pattern][$0] == stood && patterns[on.pattern].stops[$0].boards && !patterns[on.pattern].markers.contains($0)
                }) {
                    segments[index + 1] = Segment(pattern: on.pattern, first: call, last: on.last)
                    segments.remove(at: index); distances.remove(at: index); seconds.remove(at: index)
                } else { index += 1 }
            }
            // One stop on a bus between two others, or before the first: as soon walked as waited for.
            var leaving = arrival.distance
            func place(_ segment: Segment, _ call: Int) -> BusStop { patterns[segment.pattern].stops[call] }
            index = 0
            while index < segments.count, segments.count > 1 {
                let hop = segments[index], final = index == segments.count - 1
                let before = index == 0 ? origin : place(segments[index - 1], segments[index - 1].last).coordinate
                let next = final ? nil : place(segments[index + 1], segments[index + 1].first), after = next?.coordinate ?? destination
                let direct = before.distanceOnFoot(to: after), indoors = (next?.mode ?? .bus) != .bus ? 120.0 : 0
                let onFoot = direct * 1.25 / 1.2 + indoors + (index > 0 && place(segments[index - 1], 0).mode != .bus ? 120 : 0)
                let walked = (index == 0 ? access * 1.25 / 1.2 : seconds[index - 1]) + (final ? leaving * 1.25 / 1.2 : seconds[index])
                guard place(hop, hop.first).mode == .bus, direct <= 700, onFoot <= walked + Self.seconds(hop, patterns: patterns) + 240 else { index += 1; continue }
                segments.remove(at: index)
                if index == 0 { access = direct; distances.removeFirst(); seconds.removeFirst() }
                else {
                    distances.remove(at: index - 1); seconds.remove(at: index - 1)
                    if final { leaving = direct } else { distances[index - 1] = direct; seconds[index - 1] = onFoot }
                }
            }
            // A stop where something else was quicker is left out of this chain above; its last bus still calls there, and
            // the rider gets off where that leaves the least, not two stops past the door.
            if let final = segments.last {
                let pattern = patterns[final.pattern]
                func rest(_ stop: Int) -> Double? {
                    egress[calls[final.pattern][stop]].map { pattern.cumulative[stop] + $0 * 1.25 / 1.2 * walkCost }
                }
                let stops = (final.first + 1..<calls[final.pattern].count).filter { pattern.stops[$0].alights && !pattern.markers.contains($0) }
                if let best = stops.compactMap({ stop in rest(stop).map { (stop, $0) } }).min(by: { $0.1 < $1.1 }), best.0 != final.last,
                   best.1 < (rest(final.last) ?? .infinity) - 30 {
                    segments[segments.count - 1] = Segment(pattern: final.pattern, first: final.first, last: best.0)
                    leaving = egress[calls[final.pattern][best.0]] ?? leaving
                }
            }
            guard known.insert(segments.flatMap { [$0.pattern, $0.first, $0.last] }).inserted else { return nil }
            return TransitTrip(rides: segments.map { ride($0, patterns: patterns, at: date) }, accessDistance: access, egressDistance: leaving,
                transferDistance: distances.reduce(0, +), score: arrival.cost, rideSeconds: segments.map { Self.seconds($0, patterns: patterns) },
                transferDistances: distances, transferSeconds: seconds)
        }
    }

    private func timedPatterns(at date: Date, estimates: EstimateFeed? = nil) -> [Pattern] {
        let key = "\(TaipeiClock.dayNumber(date))-\(TaipeiClock.hour(date))"
        timing.lock.lock(); defer { timing.lock.unlock() }
        if timing.key != key {
            // Tuning is read here, not when the planner was built, so a remote change applies within the hour.
            let tuning = ForecastTuning.current
            timing.patterns = patterns.map { $0.timed(metadata.officialTravelTimes, at: date, tuning: tuning) }
            timing.key = key
            timing.liveKey = ""
        }
        // A trip leaving now uses the current arrival estimates where no official time applies;
        // they change every 20 seconds, so they are layered over the hour's official times.
        guard let live = TravelTimeModel.liveEstimates(estimates, at: date), let updated = live.updatedAt else { return timing.patterns }
        let liveKey = key + "|" + String(updated.timeIntervalSince1970)
        if timing.liveKey != liveKey {
            timing.livePatterns = timing.patterns.map { $0.live(live) }
            timing.liveKey = liveKey
        }
        return timing.livePatterns
    }

    public func plan(from origin: Coordinate, to destination: Coordinate, maximumWalk: Double = 1000, limit: Int = 36,
                     preferences: LiveSettings.Planning = .init(), estimates: EstimateFeed = .init(), at date: Date = Date(),
                     bikeNetwork: BikeNetwork = .empty, bikeAvailability: BikeAvailability? = nil,
                     onPreliminary: (@Sendable ([TransitTrip]) -> Void)? = nil) -> [TransitTrip] {
        var trips = planned(from: origin, to: destination, maximumWalk: maximumWalk, limit: limit, preferences: preferences, estimates: estimates,
                            at: date, bikeNetwork: bikeNetwork, bikeAvailability: bikeAvailability, onPreliminary: onPreliminary)
        // Out and back to where the trip began, only to wait on a train that runs already for one that does not.
        let straight = trips.filter { !$0.rides.dropFirst().contains { $0.boarding.coordinate.distance(to: origin) < 300 } }
        if !straight.isEmpty { trips = straight }
        trips = WholeWalk.spared(trips, from: origin, to: destination)
        // Nor to another city and back for a place down the road, after the last bus there: that one is for the morning.
        let evening = TripRanking.Night.evening(at: date), reach = origin.distance(to: destination) * 3 + 6_000
        let near = trips.filter { trip in trip.rides.allSatisfy { max($0.boarding.coordinate.distance(to: destination), $0.alighting.coordinate.distance(to: destination)) <= reach } }
        if !near.isEmpty || evening { trips = near }
        // Once the metro has closed, its first trains of the morning: planned as of then, and timed from now.
        func byMetro(_ trip: TransitTrip) -> Bool { trip.rides.contains { $0.route.mode != .bus } }
        guard !Task.isCancelled else { return trips }
        var openings = metadata.metro.morningOpenings(near: origin, within: 5_000, at: date)
        // When nothing runs any more tonight, the first buses count as much as the first metro, also far from any metro.
        // The live answers 「末班已過」 are about tonight, and a wait through the night is a trip of the morning too: between two
        // and half past four the metro of six o'clock kept the first buses out, and was then turned down as a wait at the gates.
        let tonight = evening ? trips.map { TripRanking.assessment($0, estimates: estimates, at: date, preferences: preferences) } : []
        let late = TripRanking.Night.late(at: date)
        func waits(_ trip: TripAssessment, over limit: Double) -> Bool { late && trip.waits.first.map { $0.evidence != .unknown && $0.seconds > limit } == true }
        // Tonight's last bus to a stop where the next one comes at dawn gets nobody home either.
        let nothing = evening && tonight.allSatisfy { $0.unavailable || $0.strandedSeconds > 0 || waits($0, over: TripRanking.shortestHold) }
        let known = trips
        if nothing {
            trips = zip(trips, tonight).filter { !$1.unavailable }.map { trip, timing in
                var trip = trip; if waits(timing, over: 5_400) { trip.forTheMorning = true }
                return trip
            }
        }
        if nothing, openings.isEmpty {
            let now = BusServiceWindow.secondsOfDay(at: date), midnight = date.addingTimeInterval(now < 43_200 ? -now : 86_400 - now)
            openings = [5.0, 6.5].map { midnight.addingTimeInterval($0 * 3_600) }.filter { $0 > date }
        }
        // Lines open at different times: before the last of them has, one that runs already does not settle the matter.
        guard let first = openings.first, nothing || !trips.contains(where: byMetro) || first.timeIntervalSince(date) <= 5_400 else { return trips.isEmpty ? known : trips }
        // The first line to open may be no use for this trip, which then starts with a wait for the next.
        var found: [TransitTrip] = []
        for opening in openings.prefix(3) {
            let next = planned(from: origin, to: destination, maximumWalk: maximumWalk, limit: limit, preferences: preferences, at: opening).filter { nothing || byMetro($0) }
                .filter { !$0.rides.dropFirst().contains { $0.boarding.coordinate.distance(to: origin) < 300 } }
            if !next.isEmpty { found = next }
            if let best = TripRanking.recommended(next, estimates: .init(), at: opening, limit: 1).first,
               TripRanking.assessment(best, estimates: .init(), at: opening).waitingSeconds <= 1_200 { break }
        }
        let morning = found.map { trip in
                // Behind a first bus, the metro is met in the morning, on the service planned for then.
                let bus = trip.rides.first?.route.mode == .bus
                var timed = trip.replacingRides(trip.rides.map { ride in
                    guard ride.route.mode != .bus, !bus else { return ride }
                    var ride = ride
                    ride.railService = metadata.metro.combinedService(routeID: ride.route.id, direction: ride.direction,
                        from: ride.boarding.stationID, to: ride.alighting.stationID, at: date)
                    return ride
                })
                timed.forTheMorning = true
                return timed
            }
        // Nor in the morning: the trips of tonight still tell which line has stopped running.
        guard !morning.isEmpty else { return trips.isEmpty ? known : trips }
        let unique = Dictionary((trips + morning).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return Self.balanced(TripRanking.recommended(Array(unique.values), estimates: estimates, at: date, preferences: preferences,
                                                     limit: unique.count, diverse: false), limit: limit)
    }
    private func planned(from origin: Coordinate, to destination: Coordinate, maximumWalk: Double, limit: Int,
                         preferences: LiveSettings.Planning, estimates: EstimateFeed = .init(), at date: Date,
                         bikeNetwork: BikeNetwork = .empty, bikeAvailability: BikeAvailability? = nil,
                         onPreliminary: (@Sendable ([TransitTrip]) -> Void)? = nil) -> [TransitTrip] {
        guard RegionCatalog.shared.joinsByBus(origin, destination), maximumWalk > 0, limit > 0 else { return [] }
        let profile = ProcessInfo.processInfo.environment["BUS_PLANNING_PROFILE"] == "1"
        let began = ProcessInfo.processInfo.systemUptime
        let cycling = preferences.bikeRouting && !bikeNetwork.stations.isEmpty && bikeAvailability != nil
        guard !metadata.metro.patterns.isEmpty || cycling else {
            let bus = busPlanner.plan(from: origin, to: destination, maximumWalk: maximumWalk, limit: limit,
                preferences: preferences, estimates: estimates, at: date, preservePlatforms: true)
            guard bus.isEmpty, !Task.isCancelled else { return bus }
            return Array(anyRides(from: origin, to: destination, maximumWalk: maximumWalk, patterns: timedPatterns(at: date, estimates: estimates),
                                  preferences: preferences, estimates: estimates, at: date, cancellation: Cancellation()).prefix(limit))
        }
        let patterns = timedPatterns(at: date, estimates: estimates)
        let budget = JourneySearchBudget(distance: origin.distance(to: destination), cycling: cycling)
        let bikeRadius = min(TransitBikePolicy.maximumFeederSearchMeters,preferences.bikeMaximumRideMeters, max(1_500, origin.distance(to: destination) * 0.5))
        func streetDistance(_ stop: BusStop, to c: Coordinate) -> Double {
            if stop.mode == .bus { return stop.coordinate.distance(to: c) }
            return (metadata.metro.nearestExit(stationID: stop.stationID, to: c)?.coordinate ?? stop.coordinate).distance(to: c)
        }
        var accessBikes: [String: [BikeConnection]] = [:], egressBikes: [String: [BikeConnection]] = [:]
        let bikeSearch = BikeConnectionSearch(network: bikeNetwork, availability: bikeAvailability, preferences: preferences, at: date, feederOnly:true)
        if cycling {
            // Every station is independent here, so they are worked out in parallel, each group
            // with its own search.
            let ids = stationStops.keys.sorted()
            let groupSize = max(1, (ids.count + 31) / 32)
            let chunks = stride(from: 0, to: ids.count, by: groupSize).map { ids[$0..<min(ids.count, $0 + groupSize)] }
            var found = [[(id: String, access: [BikeConnection]?, egress: [BikeConnection]?)]](repeating: [], count: chunks.count)
            found.withUnsafeMutableBufferPointer { output in
                DispatchQueue.concurrentPerform(iterations: chunks.count) { chunk in
                    let search = BikeConnectionSearch(network: bikeNetwork, availability: bikeAvailability, preferences: preferences, at: date, feederOnly: true)
                    output[chunk] = chunks[chunk].map { id in
                        let stop = stationStops[id]!
                        let access = streetDistance(stop, to: origin), egress = streetDistance(stop, to: destination)
                        var accessBikes: [BikeConnection]?, egressBikes: [BikeConnection]?
                        if access >= preferences.bikeMinimumRideMeters, access <= bikeRadius {
                            let entry = stop.mode == .bus ? stop.coordinate : metadata.metro.nearestExit(stationID: id, to: origin)?.coordinate ?? stop.coordinate
                            accessBikes = search.connections(from: origin, to: entry)
                        }
                        if egress >= preferences.bikeMinimumRideMeters, egress <= bikeRadius {
                            let exit = stop.mode == .bus ? stop.coordinate : metadata.metro.nearestExit(stationID: id, to: destination)?.coordinate ?? stop.coordinate
                            egressBikes = search.connections(from: exit, to: destination)
                        }
                        return (id, accessBikes, egressBikes)
                    }
                }
            }
            for list in found { for item in list {
                if let value = item.access { accessBikes[item.id] = value }
                if let value = item.egress { egressBikes[item.id] = value }
            } }
        }
        // Beside the bus planner, on another core.
        let stop = Cancellation()
        let any = SideWork {
            anyRides(from: origin, to: destination, maximumWalk: maximumWalk, patterns: patterns, preferences: preferences,
                     estimates: estimates, at: date, cancellation: stop)
        }
        let bus = busPlanner.plan(from: origin, to: destination, maximumWalk: maximumWalk, limit: limit,
            preferences: preferences, estimates: estimates, at: date, preservePlatforms: true,
            accessConnections: accessBikes.compactMapValues(\.first), egressConnections: egressBikes.compactMapValues(\.first),
            bikeAvailability: bikeAvailability)
        if Task.isCancelled { stop.cancel() }
        let anyTrips = any.value()
        if Task.isCancelled { return [] }
        if profile { print("PLANNING_PHASE endpoints_bus seconds=\(ProcessInfo.processInfo.systemUptime - began) access=\(accessBikes.count) egress=\(egressBikes.count) bus=\(bus.count)") }
        var previous: [String: [Label]] = [:]
        for (id, stop) in stationStops {
            let distance = streetDistance(stop, to: origin)
            if distance <= maximumWalk, !OpenWater.lies(between: stop.coordinate, and: origin) {
                let walking = distance * 1.25 / 1.2 + (stop.mode != .bus ? 120 : 0)
                let label = Label(segments: [], access: distance, distances: [], transferSeconds: [], elapsed: walking,
                    walking: walking, cost: walking * (preferences.walkingWeight + 0.35), lastStation: id, hasRail: false, family: "")
                label.lastWalk = walking; previous[id] = [label]
            }
            for bike in accessBikes[id] ?? [] {
                let station = stop.mode == .bus ? 0.0 : 120.0
                let elapsed = bike.totalSeconds + station, walking = bike.accessSeconds + bike.egressSeconds + station
                let risk = BikeRouting.supplyPenalty(bike, availability: bikeAvailability, at: date)
                let label = Label(segments: [], access: distance, distances: [], transferSeconds: [], elapsed: elapsed,
                    walking: walking, cost: JourneyPreferenceCost.score(elapsed: elapsed, walking: walking, waiting: 0,
                        transfers: 0, rentals: 1, unknownWaits: 0, supplyRisk: risk, preferences: preferences),
                    lastStation: id, hasRail: false, family: "")
                label.bikes[0] = bike; label.supplyRisk = risk; label.lastWalk = elapsed
                previous[id, default: []].append(label)
            }
        }
        var candidates: [Candidate] = []
        // Nothing here covers ground faster than 100 km/h: what is left of the way takes at least this long, so a ride
        // the wrong way is given up long before it has used the whole allowance.
        let remaining = patterns.map { $0.stops.map { $0.coordinate.distance(to: destination) / 28 } }
        let secondsOfDay = BusServiceWindow.secondsOfDay(at: date)
        let minimumWaits = patterns.map { $0.route.minimumServiceWait(direction: $0.direction, at: date, fullRouteSeconds: $0.cumulative.last ?? 0) }
        // The patterns of a round are expanded in parallel, in fixed groups. Each group keeps its
        // own caches across rounds; every cache key names its pattern, so a value is always
        // computed by the same first call as when the patterns were expanded one after another.
        let groupCount = max(1, min(patterns.count, ProcessInfo.processInfo.activeProcessorCount * 8))
        let groups = (0..<groupCount).map { (patterns.count * $0 / groupCount)..<(patterns.count * ($0 + 1) / groupCount) }
        var serviceCaches = [[String: BusDayService]](repeating: [:], count: groupCount)
        var railCaches = [[String: BusDayService]](repeating: [:], count: groupCount)
        func service(_ index: Int, ready: Double, cache serviceCache: inout [String: BusDayService]) -> BusDayService {
            let key = "\(index):\(Int(ready / 60))"
            if let value = serviceCache[key] { return value }
            let pattern = patterns[index], value: BusDayService
            if pattern.route.mode == .bus { value = pattern.route.servicePlans[pattern.direction]?.service(at: date.addingTimeInterval(ready)) ?? .init() }
            else { value = metadata.metro.service(routeID: pattern.route.id, direction: pattern.direction, at: date.addingTimeInterval(ready)) ?? .init() }
            serviceCache[key] = value; return value
        }
        // Rail waits count every service that stops here and reaches the destination stop.
        func railService(_ index: Int, from: Int, to: Int?, ready: Double, cache railCache: inout [String: BusDayService]) -> BusDayService {
            let key = "\(index):\(from):\(to ?? -1):\(Int(ready / 60))"
            if let value = railCache[key] { return value }
            let pattern = patterns[index]
            let moment = date.addingTimeInterval(ready)
            var value = metadata.metro.combinedService(routeID: pattern.route.id, direction: pattern.direction,
                from: pattern.stops[from].stationID, to: to.map { pattern.stops[$0].stationID }, at: moment) ?? .init()
            // Of the hundreds of trains of three days, a wait looks at the next few.
            if value.departures.count > 40 {
                let now = Int(BusServiceWindow.secondsOfDay(at: moment) / 60), next = value.departures.filter { $0 >= now - 2 }.prefix(20)
                // Counted from the midnight before setting out, as every wait of this search is.
                let later = Int((TaipeiClock.midnight(moment).timeIntervalSince(TaipeiClock.midnight(date)) / 60).rounded())
                if !next.isEmpty { value.departures = next.map { $0 + later } }
            }
            railCache[key] = value; return value
        }
        // Bike transfers are street connections in the same search, not a later rewrite
        // of a route already selected for walking. The spatial index and corridor diversity
        // bound work without selecting only the two nearest metro lines.
        // Cells are numbered rather than named, and each station's distance to the destination is
        // kept beside it, because every transfer station scans the 49 cells around it.
        func transferCell(_ x: Int, _ y: Int) -> Int { x &* 1_000_003 &+ y }
        let transferStops = cycling ? Array(stationStops.values) : []
        let transferGrid = Dictionary(grouping: transferStops.indices, by: {
            transferCell(Int(floor(transferStops[$0].coordinate.longitude / 0.01)), Int(floor(transferStops[$0].coordinate.latitude / 0.01)))
        })
        let destinationPotential = transferStops.map { $0.coordinate.distance(to: destination) / 12 }
        let transferIDs = transferStops.map(\.stationID), transferPoints = transferStops.map(\.coordinate)
        var streetLinks: [String: [(Link, BikeConnection?)]] = [:]
        /// A station's walking links and, when cycling, its bicycle links. It reads only what the
        /// search fixed beforehand, so several stations can be worked out at once, each with its own `search`.
        func streetConnections(from id: String, search bikeSearch: BikeConnectionSearch) -> [(Link, BikeConnection?)] {
            var result = (links[id] ?? []).map { ($0, Optional<BikeConnection>.none) }
            guard cycling, let stop = stationStops[id] else { return result }
            let start = stop.mode == .bus ? stop.coordinate : metadata.metro.nearestExit(stationID: id, to: destination)?.coordinate ?? stop.coordinate
            guard bikeSearch.stations(near: start).contains(where: {
                BikeRouting.confirmed($0, availability: bikeAvailability, renting: true, at: date)
            }) else { return result }
            // Targets in order of cost, then station: the rail targets all, the rest only until
            // the corridor slots fill, so they are drawn from a heap instead of sorting thousands.
            var heap: [(cost: Double, index: Int)] = []
            let indoors = Set((links[id] ?? []).filter(\.internalWalk).map(\.id))
            let x = Int(floor(start.longitude / 0.01)), y = Int(floor(start.latitude / 0.01))
            for dx in -3...3 { for dy in -3...3 {
                for index in transferGrid[transferCell(x + dx, y + dy)] ?? [] {
                    guard transferIDs[index] != id, !indoors.contains(transferIDs[index]) else { continue }
                    let distance = start.distance(to: transferPoints[index])
                    if distance >= preferences.bikeMinimumRideMeters, distance <= min(2_500, bikeRadius) {
                        heap.append((distance / preferences.bikeSpeed + destinationPotential[index], index))
                    }
                }
            } }
            func precedes(_ a: (cost: Double, index: Int), _ b: (cost: Double, index: Int)) -> Bool {
                a.cost == b.cost ? transferIDs[a.index] < transferIDs[b.index] : a.cost < b.cost
            }
            let railTargets = heap.filter { transferStops[$0.index].mode != .bus }.sorted(by: precedes).map { transferStops[$0.index] }
            func siftDown(_ start: Int, _ count: Int) {
                var parent = start
                while true {
                    let left = 2 * parent + 1, right = left + 1
                    var smallest = parent
                    if left < count, precedes(heap[left], heap[smallest]) { smallest = left }
                    if right < count, precedes(heap[right], heap[smallest]) { smallest = right }
                    if smallest == parent { return }
                    heap.swapAt(parent, smallest); parent = smallest
                }
            }
            for index in stride(from: heap.count / 2 - 1, through: 0, by: -1) { siftDown(index, heap.count) }
            var remaining = heap.count
            func nextTarget() -> BusStop? {
                guard remaining > 0 else { return nil }
                let first = heap[0]
                remaining -= 1
                heap.swapAt(0, remaining)
                siftDown(0, remaining)
                return transferStops[first.index]
            }
            var corridors = Set<String>(), added = Set<String>()
            // Include every published outdoor interchange even when its corridor is also
            // represented by another nearby station. Indoor transfers never rent a bike.
            var eligible = (links[id] ?? []).filter { !$0.internalWalk && $0.distance >= preferences.bikeMinimumRideMeters }
                .compactMap { stationStops[$0.id] }
            // Nearby bus route numbers must not crowd every rail line out of the
            // transfer budget. Include the nearest useful platform of each line,
            // then fill the remaining corridor slots using the same travel bound.
            for other in railTargets {
                let route = metadata.routes[other.routeID]
                let corridor = "rail:" + (route?.lineCode ?? other.routeID)
                if corridors.insert(corridor).inserted { eligible.append(other) }
            }
            while let other = nextTarget() {
                let route = metadata.routes[other.routeID]
                let corridor = other.mode == .bus ? "bus:" + (route?.parentID ?? other.routeID) : "rail:" + (route?.lineCode ?? other.routeID)
                if corridors.insert(corridor).inserted { eligible.append(other) }
                if corridors.count >= (budget.candidates > 54 ? 12 : 8) { break }
            }
            for other in eligible where added.insert(other.stationID).inserted {
                let end = other.mode == .bus ? other.coordinate : metadata.metro.nearestExit(stationID: other.stationID, to: start)?.coordinate ?? other.coordinate
                let distance = start.distance(to: end)
                let station = (stop.mode == .bus ? 0.0 : 90) + (other.mode == .bus ? 0.0 : 120)
                for bike in bikeSearch.connections(from: start, to: end) {
                    result.append((Link(id: other.stationID, distance: distance, seconds: bike.totalSeconds + station, internalWalk: false), bike))
                }
            }
            return result
        }
        func connections(from id: String) -> [(Link, BikeConnection?)] {
            if let cached = streetLinks[id] { return cached }
            let result = streetConnections(from: id, search: bikeSearch)
            streetLinks[id] = result; return result
        }
        func materialize(_ values: [Candidate], maximum: Int) -> [TransitTrip] {
            let grouped = Dictionary(grouping:values,by:{ candidate in
                candidate.label.family + "|bikes:" + (candidate.label.bikes.keys.sorted().map(String.init) + (candidate.bike == nil ? [] : ["end"])).joined(separator: "-")
            })
            var representative: [Candidate] = []
            for pool in grouped.values { representative.append(contentsOf:pool.sorted { $0.score < $1.score }.prefix(3)) }
            representative.sort { $0.score == $1.score ? $0.label.family < $1.label.family : $0.score < $1.score }
            // A bicycle makes nearly every route a little faster, so by score alone its variants fill the whole
            // list and the plain ways of making the trip (the metro with a transfer, a second bus) never reach
            // the rider. Half the places are kept for routes that need no rental; whatever they do not use
            // goes to the best of the rest.
            let plain = representative.filter { $0.label.bikes.isEmpty && $0.bike == nil }.prefix(maximum / 2)
            let plainCount = plain.count
            let withBikes = representative.filter { !($0.label.bikes.isEmpty && $0.bike == nil) }.prefix(maximum - plainCount)
            let spare = maximum - plainCount - withBikes.count
            let retained = Array(plain) + Array(withBikes) +
                Array(representative.filter { $0.label.bikes.isEmpty && $0.bike == nil }.dropFirst(plainCount).prefix(max(0, spare)))
            let results = retained.map { candidate -> TransitTrip in
                let label = candidate.label
                let rides = label.segments.map { ride($0, patterns: patterns, at: date) }
                let times = label.segments.map { Self.seconds($0, patterns: patterns) }
                var trip = TransitTrip(rides:rides,accessDistance:label.access,egressDistance:candidate.egress,
                    transferDistance:label.distances.reduce(0,+),score:candidate.score,rideSeconds:times,
                    transferDistances:label.distances,transferSeconds:label.transferSeconds)
                var connections = label.bikes
                if let bike = candidate.bike { connections[rides.count] = bike }
                trip = trip.withBikeConnections(connections, supplyRisk: candidate.supplyRisk)
                return trip
            }
            return results
        }
        if !bus.isEmpty { onPreliminary?(Array(bus.prefix(3))) }
        // Three transfers cover bus–metro–metro–bus and cross-branch rail journeys.
        for round in 0..<4 {
            if Task.isCancelled { return [] }
            // A completed itinerary is an upper bound. Continue to keep a generous
            // convenience window, with a separate no-rental bound so a quick bicycle
            // estimate can never eliminate every walk-to-transit alternative.
            let allBest = min(bus.map(\.score).min() ?? .infinity, anyTrips.first?.score ?? .infinity, candidates.map(\.score).min() ?? .infinity)
            let footBest = min(bus.filter { $0.bikeConnections.isEmpty }.map(\.score).min() ?? .infinity, anyTrips.first?.score ?? .infinity,
                candidates.filter { $0.label.bikes.isEmpty && $0.bike == nil }.map(\.score).min() ?? .infinity)
            func ceiling(_ label: Label) -> Double {
                let best = label.bikes.isEmpty ? footBest : allBest
                return best + max(1200, best * 0.35)
            }
            var arrived: [String: [Label]] = [:]
            func admit(_ label: Label, into pool: inout [Label]) {
                // A cheaper but later label must not erase a path which can catch an
                // earlier connection. Rental count and remaining boarding time both matter.
                if pool.contains(where: { $0.cost <= label.cost && $0.elapsed <= label.elapsed && $0.walking <= label.walking &&
                    $0.bikes.count <= label.bikes.count && $0.hasRail == label.hasRail && $0.previousSpread <= label.previousSpread &&
                    $0.unknownWaits <= label.unknownWaits }) { return }
                prune(&pool, with: label)
            }
            /// The pools that inserting every label of `lists`, in order, into empty pools would give.
            /// A station's pool depends only on the labels for that station, in their order, so the
            /// stations are worked out in parallel; they are then stored in the order each first
            /// appeared, which is the order inserting them one by one would have added them.
            func pools(_ lists: [[(String, Label)]]) -> [String: [Label]] {
                var order: [String] = [], position: [String: Int] = [:], grouped: [[Label]] = []
                for list in lists { for (id, label) in list {
                    if let index = position[id] { grouped[index].append(label) }
                    else { position[id] = order.count; order.append(id); grouped.append([label]) }
                } }
                let groups = grouped
                var merged = [[Label]](repeating: [], count: groups.count)
                let size = max(1, (groups.count + groupCount - 1) / groupCount)
                merged.withUnsafeMutableBufferPointer { output in
                    DispatchQueue.concurrentPerform(iterations: (groups.count + size - 1) / size) { chunk in
                        for index in (chunk * size)..<min(groups.count, (chunk + 1) * size) {
                            var pool: [Label] = []
                            for label in groups[index] { admit(label, into: &pool) }
                            output[index] = pool
                        }
                    }
                }
                var values: [String: [Label]] = [:]
                for (index, id) in order.enumerated() { values[id] = merged[index] }
                return values
            }
            func prune(_ pool: inout [Label], with label: Label) {
                pool.removeAll { label.cost <= $0.cost && label.elapsed <= $0.elapsed && label.walking <= $0.walking &&
                    label.bikes.count <= $0.bikes.count && label.hasRail == $0.hasRail && label.previousSpread <= $0.previousSpread &&
                    label.unknownWaits <= $0.unknownWaits }
                pool.append(label)
                guard pool.count > budget.labels else { return }
                pool.sort { $0.cost == $1.cost ? $0.elapsed < $1.elapsed : $0.cost < $1.cost }
                // Preserve the earliest connection and least walking, not a rectangle
                // made from several different labels which can erase a useful tradeoff.
                let fastest = pool.min { $0.elapsed < $1.elapsed }!
                let leastWalk = pool.min { $0.walking < $1.walking }!
                var kept: [Label] = []
                for candidate in [pool[0],fastest,leastWalk] + pool {
                    if kept.count == budget.labels { break }
                    if !kept.contains(where: { $0.elapsed == candidate.elapsed && $0.walking == candidate.walking &&
                        $0.cost == candidate.cost && $0.family == candidate.family && $0.bikeMask == candidate.bikeMask }) { kept.append(candidate) }
                }
                pool = kept
            }
            // Each group lists its labels in pattern order; inserting the lists one after another
            // gives the same pools as expanding every pattern in turn.
            var expanded = [[(String, Label)]](repeating: [], count: groupCount)
            let reached = previous
            expanded.withUnsafeMutableBufferPointer { output in
            serviceCaches.withUnsafeMutableBufferPointer { serviceSlots in
            railCaches.withUnsafeMutableBufferPointer { railSlots in
            DispatchQueue.concurrentPerform(iterations: groupCount) { group in
                var found: [(String, Label)] = []
                for pIndex in groups[group] {
                    let pattern = patterns[pIndex]
                        var boarding: [(label: Label, index: Int, wait: Double, railHeadway: Double?, unknown: Bool)] = []
                        for index in pattern.stops.indices where !pattern.markers.contains(index) {
                            let stop = pattern.stops[index]
                            // Ride only after boarding; this prevents zero-station transfer legs.
                            for boarded in boarding where stop.alights {
                                let source = boarded.label, seconds: Double
                                let boardingDwell = boarded.index > 0 && pattern.dwell.indices.contains(boarded.index) ? pattern.dwell[boarded.index] : 0
                                seconds = pattern.cumulative[index] - pattern.cumulative[boarded.index] - boardingDwell
                                let fixedCost = source.cost + seconds + (boarded.unknown ? 180 : 0) + (round > 0 ? preferences.effectiveTransferPenaltySeconds : 0)
                                let ahead = remaining[pIndex][index]
                                if fixedCost + ahead + boarded.wait * preferences.waitingWeight > ceiling(source) { continue }
                                // Short-turn trains that stop short of this stop do not help: wait for
                                // the sparser service that does reach it.
                                var wait = boarded.wait
                                if let near = boarded.railHeadway,
                                   let far = railService(pIndex, from: boarded.index, to: index, ready: source.elapsed, cache: &railSlots[group]).headway?.midpoint,
                                   far > near { wait *= far / near }
                                let elapsed = source.elapsed + wait + seconds
                                guard elapsed.isFinite, elapsed < 4 * 3600 else { continue }
                                let cost = fixedCost + wait * preferences.waitingWeight
                                if cost + ahead > ceiling(source) { continue }
                                let label = Label(segments: source.segments + [Segment(pattern: pIndex, first: boarded.index, last: index)],
                                    access: source.access, distances: source.distances, transferSeconds: source.transferSeconds,
                                    elapsed: elapsed, walking: source.walking,
                                    cost: cost,
                                    lastStation: stop.stationID, hasRail: source.hasRail || pattern.route.mode != .bus,
                                    family: source.family + "|" + pattern.route.parentID)
                                label.bikes = source.bikes; label.supplyRisk = source.supplyRisk
                                label.unknownWaits = source.unknownWaits + (boarded.unknown ? 1 : 0)
                                label.previousSpread = seconds * (pattern.route.mode == .bus ? RidingTimeEstimate.Evidence.officialProfile : .railProfile).spreadFraction
                                found.append((stop.stationID, label))
                            }
                            guard index < pattern.stops.count - 1, stop.boards else { continue }
                            for source in reached[stop.stationID] ?? [] {
                                if source.segments.contains(where: { $0.pattern == pIndex }) { continue }
                                if let last = source.segments.last {
                                    let previousRoute = patterns[last.pattern].route
                                    // Bus-only chains are already handled by the indexed bus planner.
                                    // A mixed search must not expand the entire city's bus–bus graph
                                    // before it has entered rail; one feeder on each side is retained.
                                    // The indexed bus planner covers ordinary bus-bus changes.
                                    // The round search adds bus-bus links when a real bicycle
                                    // connection between them makes a new boarding point reachable.
                                    if previousRoute.mode == .bus && pattern.route.mode == .bus &&
                                        source.bikes[source.segments.count] == nil { continue }
                                    if previousRoute.mode == .bus && pattern.route.mode == .bus && previousRoute.parentID == pattern.route.parentID { continue }
                                    if patterns[last.pattern].stops[last.first].stationID == stop.stationID { continue }
                                    // Changing trains within one metro line helps only onto a branch. A service that
                                    // also calls where the rider boarded could simply have been taken from there.
                                    if previousRoute.mode != .bus, pattern.route.mode != .bus, previousRoute.lineCode == pattern.route.lineCode,
                                       pattern.stops.contains(where: { $0.stationID == patterns[last.pattern].stops[last.first].stationID }) { continue }
                                }
                                let rail = pattern.route.mode != .bus
                                let currentService = rail ? railService(pIndex, from: index, to: nil, ready: source.elapsed, cache: &railSlots[group]) : service(pIndex, ready: source.elapsed, cache: &serviceSlots[group])
                                let official = estimates.value(routeID: pattern.route.parentID, stopID: stop.id, at: date) ?? (currentService.rests ? -4 : nil)
                                if let official, [-2,-3,-4].contains(official) { continue }
                                // No rail service runs from here right now (e.g. a short-turn pattern
                                // published as 0 for this period): never treat that as a short wait.
                                if rail, official == nil, currentService.headway == nil { continue }
                                let buffer = ConnectionTiming.buffer(first: round == 0, walking: source.lastWalk,
                                    from: source.segments.last.map { patterns[$0.pattern].route.mode }, to: pattern.route.mode,
                                    internalTransfer: source.internalWalk, samePlatform: source.segments.last.map {
                                        patterns[$0.pattern].stops[$0.last].stationID == stop.stationID
                                    } ?? false, previousSpread: source.previousSpread)
                                let wait = BoardingTime.wait(official: official, readyAt: source.elapsed, buffer: buffer,
                                    service: currentService, secondsOfDay: secondsOfDay, boardingOffset: pattern.cumulative[index], minimumServiceWait: minimumWaits[pIndex])
                                if pattern.route.mode != .bus && wait.evidence != .official {
                                    guard pattern.windows.indices.contains(index), let window = pattern.windows[index] else { continue }
                                    let t = (secondsOfDay + source.elapsed + wait.seconds).truncatingRemainder(dividingBy: 86400)
                                    let first = Double(window.firstMinute * 60), last = Double(window.lastMinute * 60)
                                    if first <= last ? t < first || t > last : t < first && t > last { continue }
                                }
                                boarding.append((source, index, wait.seconds,
                                                 rail && wait.evidence == .headway ? currentService.headway?.midpoint : nil,
                                                 wait.evidence == .unknown))
                            }
                            // Keep independent arrival/walking tradeoffs without a combinatorial explosion.
                            if boarding.count > 8 {
                                boarding.sort { ($0.label.cost + $0.wait - pattern.cumulative[$0.index]) < ($1.label.cost + $1.wait - pattern.cumulative[$1.index]) }
                                boarding = Array(boarding.prefix(8))
                            }
                        }
                }
                output[group] = found
            } } } }
            arrived = pools(expanded)
            for (id, labels) in arrived {
                guard let stop = stationStops[id] else { continue }
                let egress = streetDistance(stop, to: destination)
                if egress <= maximumWalk, !OpenWater.lies(between: stop.coordinate, and: destination) {
                    for label in labels where label.hasRail || !label.bikes.isEmpty {
                        let finalAccess = stop.mode != .bus ? 90.0 : 0
                        candidates.append(Candidate(label:label,egress:egress,score:label.cost + (egress * 1.25 / 1.2 + finalAccess) * (preferences.walkingWeight + 0.35), supplyRisk: label.supplyRisk))
                    }
                }
                for label in labels {
                    for bike in egressBikes[id] ?? [] {
                        let finalAccess = stop.mode == .bus ? 0.0 : 90.0
                        let elapsed = bike.totalSeconds + finalAccess
                        let foot = bike.accessSeconds + bike.egressSeconds + finalAccess
                        let risk = BikeRouting.supplyPenalty(bike, availability: bikeAvailability,
                            pickupAfter: label.elapsed + finalAccess, at: date)
                        let extra = JourneyPreferenceCost.score(elapsed: elapsed, walking: foot, waiting: 0,
                            transfers: 0, rentals: 1, unknownWaits: 0, supplyRisk: risk, preferences: preferences)
                        candidates.append(Candidate(label: label, egress: egress, score: label.cost + extra,
                            bike: bike, supplyRisk: label.supplyRisk + risk))
                    }
                }
            }
            if round < 2, onPreliminary != nil, !candidates.isEmpty, !Task.isCancelled {
                let early = materialize(candidates, maximum: 6)
                onPreliminary?(TripRanking.recommended(early, estimates: estimates, at: date,
                    preferences: preferences, limit: 3, diverse: false))
            }
            if round == 3 { break }
            var next: [String: [Label]] = [:]
            if cycling {
                // Bicycle links take most of this step; the stations reached for the first time
                // are worked out in parallel before the links are followed in the usual order.
                let missing = arrived.filter { id, labels in streetLinks[id] == nil && labels.contains(where: { $0.cost <= ceiling($0) }) }.keys.sorted()
                let groupSize = max(1, (missing.count + groupCount - 1) / groupCount)
                let chunks = stride(from: 0, to: missing.count, by: groupSize).map { missing[$0..<min(missing.count, $0 + groupSize)] }
                var computed = [[(String, [(Link, BikeConnection?)])]](repeating: [], count: chunks.count)
                computed.withUnsafeMutableBufferPointer { output in
                    DispatchQueue.concurrentPerform(iterations: chunks.count) { chunk in
                        let search = BikeConnectionSearch(network: bikeNetwork, availability: bikeAvailability,
                            preferences: preferences, at: date, feederOnly: true)
                        output[chunk] = chunks[chunk].map { ($0, streetConnections(from: $0, search: search)) }
                    }
                }
                for list in computed { for (id, value) in list { streetLinks[id] = value } }
            }
            // The labels each station's links lead to are made in parallel, then inserted in the
            // order the stations, links and labels have always been visited, so the pools come out
            // the same. Every link a station needs is worked out first; making labels only reads them.
            // compactMap keeps the dictionary's own order; filter would build a new dictionary with another.
            let sources = arrived.compactMap { id, labels in labels.contains(where: { $0.cost <= ceiling($0) }) ? (id: id, labels: labels) : nil }
            for source in sources { _ = connections(from: source.id) }
            let reachable = streetLinks
            let sourceGroup = max(1, (sources.count + groupCount - 1) / groupCount)
            let sourceChunks = stride(from: 0, to: sources.count, by: sourceGroup).map { $0..<min(sources.count, $0 + sourceGroup) }
            var made = [[(String, Label)]](repeating: [], count: sourceChunks.count)
            made.withUnsafeMutableBufferPointer { output in
                DispatchQueue.concurrentPerform(iterations: sourceChunks.count) { chunk in
                    var found: [(String, Label)] = []
                    for source in sources[sourceChunks[chunk]] {
                        for (link, bike) in reachable[source.id] ?? [] {
                            for label in source.labels {
                                if label.cost > ceiling(label) { continue }
                                if let last = label.segments.last, patterns[last.pattern].route.mode == .bus,
                                   stationStops[link.id]?.mode == .bus, bike == nil { continue }
                                // Same platform changing trains still includes a short platform allowance.
                                let duration = link.seconds
                                let foot = bike.map { max(0, duration - $0.rideSeconds - $0.handlingSeconds) } ?? duration
                                let risk = bike.map { BikeRouting.supplyPenalty($0, availability: bikeAvailability, pickupAfter: label.elapsed, at: date) } ?? 0
                                let extra = JourneyPreferenceCost.score(elapsed: duration, walking: foot, waiting: 0, transfers: 0,
                                    rentals: bike == nil ? 0 : 1, unknownWaits: 0, supplyRisk: risk, preferences: preferences)
                                let value = Label(segments: label.segments, access: label.access, distances: label.distances + [link.distance],
                                    transferSeconds: label.transferSeconds + [duration], elapsed: label.elapsed + duration,
                                    walking: label.walking + foot, cost: label.cost + extra,
                                    lastStation: link.id, hasRail: label.hasRail, family: label.family)
                                value.bikes = label.bikes
                                if let bike { value.bikes[label.segments.count] = bike }
                                value.supplyRisk = label.supplyRisk + risk; value.lastWalk = duration
                                value.internalWalk = link.internalWalk; value.previousSpread = label.previousSpread
                                value.unknownWaits = label.unknownWaits
                                found.append((link.id, value))
                            }
                        }
                    }
                    output[chunk] = found
                }
            }
            next = pools(made)
            previous = next
            if profile { print("PLANNING_PHASE round=\(round) seconds=\(ProcessInfo.processInfo.systemUptime - began) nodes=\(previous.count) candidates=\(candidates.count) transfer_nodes=\(streetLinks.count)") }
        }
        let results = materialize(candidates, maximum: max(36, limit * 2))
        let unique = Dictionary((bus + results + anyTrips).map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.score < b.score ? a : b })
        if profile { print("PLANNING_PHASE complete seconds=\(ProcessInfo.processInfo.systemUptime - began) materialized=\(unique.count)") }
        let ordered = TripRanking.recommended(Array(unique.values), estimates: estimates, at: date, preferences: preferences,
                                              limit: unique.count, diverse: false)
        return Self.balanced(ordered, limit: limit)
    }

    /// The best `limit` trips, with half the places kept for trips that need no bicycle so that rentals,
    /// which shave time off almost any route, cannot crowd every other way of travelling out of the list.
    /// One of those is the best by metro: live, half a dozen ways may all count on the same bus passing now, and
    /// once it has gone not one of them is left. The order given (best first) is preserved.
    public static func balanced(_ ordered: [TransitTrip], limit: Int) -> [TransitTrip] {
        guard ordered.count > limit else { return ordered }
        let plain = ordered.filter(\.bikeConnections.isEmpty)
        var ordinary = Array(plain.prefix(limit / 2))
        func steady(_ trip: TransitTrip) -> Bool { trip.rides.contains { $0.route.mode.isMetro } }
        if ordinary.count > 1, !ordinary.contains(where: steady), let metro = plain.first(where: steady) { ordinary[ordinary.count - 1] = metro }
        var kept = Set(ordinary.map(\.id))
        for trip in ordered where kept.count < limit { kept.insert(trip.id) }
        return ordered.filter { kept.contains($0.id) }
    }
}

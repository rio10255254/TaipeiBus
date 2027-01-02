import Foundation

/// What to ask the shared relay (supabase/functions/live): the buses of one stop name in a city outside Taipei, or how
/// late the railway's trains run. Only the stop's name goes with it.
public enum CityLiveQuestion: Hashable, Sendable {
    case stop(city: String, name: String)
    case railway

    /// The cities TDX has arrivals for, by the app's names of their timetables; the coaches' parts are one to TDX.
    static let cities: Set<String> = ["txg", "khh", "tyn", "kel", "tnn", "hsz", "hsq", "mia", "cha", "nan", "yun", "cyq", "cyi", "pif", "ila", "hua", "ttt", "thb"]
    static func city(of source: String) -> String? {
        let city = source.hasPrefix("thb") ? "thb" : source
        return cities.contains(city) ? city : nil
    }
    /// What there is to ask about these stops: one question for each city and name.
    public static func about(_ stops: [BusStop], metadata: TransitMetadata) -> [CityLiveQuestion] {
        var seen = Set<CityLiveQuestion>()
        return stops.compactMap { stop in
            guard stop.mode == .bus, let route = metadata.routes[stop.routeID], metadata.isTimetabled(route), let city = city(of: route.source) else { return nil }
            let question = CityLiveQuestion.stop(city: city, name: stop.name)
            return seen.insert(question).inserted ? question : nil
        }
    }
    public func url(base: String) -> URL? {
        guard var parts = URLComponents(string: base + "/functions/v1/live") else { return nil }
        switch self {
        case .stop(let city, let name): parts.queryItems = [URLQueryItem(name: "city", value: city), URLQueryItem(name: "stop", value: name)]
        case .railway: parts.queryItems = [URLQueryItem(name: "rail", value: "tra")]
        }
        // A plus in a name would be read as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }
}

/// A bus on its way to a stop, or why none is.
public struct CityArrival: Equatable, Sendable {
    /// Without the city's letters, which the app and TDX do not agree on.
    let route: String, variant: String, direction: String, sequence: Int
    /// Seconds from `observedAt`, or a status as in Taipei's own feed.
    let value: Int, observedAt: Date?
}

public struct RailDelay: Equatable, Sendable {
    public let minutes: Int, observedAt: Date
    public init(minutes: Int, observedAt: Date) { self.minutes = minutes; self.observedAt = observedAt }
}

public enum CityLiveFeed {
    /// Older than this, a bus has long moved on.
    static let memory: TimeInterval = 300

    private static func rows(_ data: Data) throws -> (at: Date, rows: [[Any]]) {
        guard data.count <= 1_024 * 1_024, let body = try JSONSerialization.jsonObject(with: data) as? [String: Any], let at = body["at"] as? Double,
              at > 1_700_000_000, let rows = body["rows"] as? [[Any]], rows.count <= 2_000 else { throw FeedError.invalid("Relay") }
        return (Date(timeIntervalSince1970: at), rows)
    }
    private static func tail(_ id: String) -> String { String(id.drop { $0.isASCII && $0.isUppercase }) }

    public static func arrivals(_ data: Data) throws -> (at: Date, arrivals: [CityArrival]) {
        let (at, rows) = try rows(data)
        return (at, rows.compactMap { row in
            guard row.count == 6, let route = row[0] as? String, let variant = row[1] as? String, let direction = row[2] as? Int, (0...1).contains(direction),
                  let sequence = row[3] as? Int, let value = row[4] as? Int, (-4..<86_400).contains(value), let said = row[5] as? Double else { return nil }
            return CityArrival(route: tail(route), variant: tail(variant), direction: String(direction), sequence: sequence, value: value,
                               observedAt: said > 0 ? Date(timeIntervalSince1970: said) : nil)
        })
    }

    /// The answer as the app keeps every arrival: by route and stop, counted from `at`. `stops` are those of that name.
    public static func estimates(_ arrivals: [CityArrival], at: Date, stops: [BusStop], metadata: TransitMetadata) -> EstimateFeed {
        var seconds: [String: Int] = [:]
        for stop in stops {
            // 「TNN100190:0:12」: the variant, the way and the place along it.
            let variant = tail(String(stop.id.prefix { $0 != ":" })), parent = tail(metadata.route(at: stop)?.parentID ?? stop.routeID)
            let same = arrivals.filter { $0.direction == stop.direction && $0.variant == variant }
            // Where the app has both ways under one number, TDX ends each with a digit of its own.
            let mine = !same.isEmpty || parent == variant ? same
                : arrivals.filter { $0.direction == stop.direction && $0.route == parent && $0.variant.count == variant.count && $0.variant.dropLast() == variant.dropLast() }
            // A name may come twice along a route: the nearest place of the two.
            guard let best = mine.min(by: { place($0, stop) < place($1, stop) }) else { continue }
            let twins = stops.filter { $0.id != stop.id && $0.direction == stop.direction && $0.id.prefix { $0 != ":" } == stop.id.prefix { $0 != ":" } }
            guard twins.allSatisfy({ place(best, $0) > place(best, stop) }) else { continue }
            var value = best.value
            // 「尚未發車」 says less than the timetable, which knows when it will leave.
            if value == -1 { continue }
            if value >= 0, let said = best.observedAt {
                let age = at.timeIntervalSince(said)
                guard age <= memory else { continue }
                value = max(0, value - Int(max(0, age)))
            }
            // A board asks by the stop's own route, a trip by the one its variants share.
            for id in Set([stop.routeID, metadata.route(at: stop)?.parentID ?? stop.routeID]) { seconds[id + ":" + stop.id] = value }
        }
        return EstimateFeed(seconds: seconds, updatedAt: at)
    }
    private static func place(_ arrival: CityArrival, _ stop: BusStop) -> Int { arrival.sequence == 0 ? 0 : abs(arrival.sequence - stop.sequence) }

    /// How late each train is, by the number riders know it by.
    public static func delays(_ data: Data) throws -> (at: Date, delays: [String: RailDelay]) {
        let (at, rows) = try rows(data)
        return (at, Dictionary(rows.compactMap { row -> (String, RailDelay)? in
            guard row.count == 5, let number = row[0] as? String, let minutes = row[3] as? Int, (0...1_440).contains(minutes), let said = row[4] as? Double else { return nil }
            let observed = said > 0 ? Date(timeIntervalSince1970: said) : at, shown = String(number.drop { $0 == "0" })
            // A train not heard of for a while has reached its end, or nobody knows.
            guard !shown.isEmpty, at.timeIntervalSince(observed) < 1_200 else { return nil }
            return (shown, RailDelay(minutes: minutes, observedAt: observed))
        }, uniquingKeysWith: { a, b in a.observedAt >= b.observedAt ? a : b }))
    }
    /// The same for the trains on the map, carrying on from where each is drawn now.
    public static func news(_ delays: [String: RailDelay], trains: [ScheduledTrain], after old: [String: LiveTrainNews], fetchedAt: Date, at date: Date) -> [String: LiveTrainNews] {
        Dictionary(trains.compactMap { train -> (String, LiveTrainNews)? in
            guard train.kind != nil, train.lineID == "rail:TRA", let delay = delays[train.number] else { return nil }
            let target = Double(delay.minutes * 60), before = old[train.id]?.lag
            // First heard of: straight to where it is.
            let lag = before.map { $0.to == target ? $0 : TrainLag(from: $0.value(at: date), to: target, since: date) } ?? TrainLag(from: target, to: target, since: date)
            return (train.id, LiveTrainNews(lag: lag, observedAt: fetchedAt, crowding: []))
        }, uniquingKeysWith: { a, _ in a })
    }
}

/// When to leave the shared relay alone. Every phone asks the same free account, so each learns from its own answers
/// to ask less where asking does not help, and asks as before from the first good answer on.
public struct RelayPatience: Sendable {
    public enum Reply: Sendable {
        case answer
        /// There is no such relay: no use asking at the next stop either.
        case absent
        /// The account may ask only a few times a minute, so the first refusal is likely over in moments; when they
        /// go on, the day's or the month's calls are spent.
        case spent
        /// The ministry's server failed or was slow. Once is nothing; time and again costs calls for no answer.
        case trouble
    }
    private var until = Date.distantPast
    private var refusals = 0, troubles = 0
    public init() {}
    public func mayAsk(at date: Date) -> Bool { date >= until }
    public mutating func heard(_ reply: Reply, at date: Date) {
        switch reply {
        case .answer: refusals = 0; troubles = 0
        case .absent: until = date.addingTimeInterval(1_800)
        case .spent:
            refusals += 1
            until = date.addingTimeInterval(min(900, 15 * pow(2, Double(min(refusals, 8)))))
        case .trouble:
            troubles += 1
            if troubles >= 3 { until = date.addingTimeInterval(min(900, 60 * pow(2, Double(min(troubles - 3, 6))))) }
        }
    }
}

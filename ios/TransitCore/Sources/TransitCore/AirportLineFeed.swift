import Foundation

/// How far a train runs behind its published times (before them, if negative). A new figure is caught up with
/// gradually, so that the train on the map neither jumps nor runs backwards.
public struct TrainLag: Equatable, Sendable {
    public let from: Double, to: Double, since: Date
    static let pace = 0.5
    public init(from: Double, to: Double, since: Date) { self.from = from; self.to = to; self.since = since }
    public func value(at date: Date) -> Double {
        let moved = max(0, date.timeIntervalSince(since)) * Self.pace
        return to >= from ? min(to, from + moved) : max(to, from - moved)
    }
}

/// How full one car is, as the operator colours it.
public enum CarCrowding: Int, Sendable, CaseIterable {
    case roomy, some, busy, packed
    init?(color: String) {
        switch color.uppercased() {
        case "#04D77E": self = .roomy
        case "#FEDB1F": self = .some
        case "#F89620": self = .busy
        default:
            // The fullest has not been seen yet; anything clearly red is taken for it.
            guard color.count == 7, let value = Int(color.dropFirst(), radix: 16), value >> 16 > 180, (value >> 8) & 255 < 120 else { return nil }
            self = .packed
        }
    }
}

/// One train of the airport line as its operator last saw it.
public struct AirportTrainReport: Equatable, Sendable {
    public let car: String, express: Bool, direction: String
    /// Station numbers along the line (9.5 for A9a); equal while it stands at one.
    public let from: Double, to: Double
    public let observedAt: Date
    public let crowding: [CarCrowding]
    public init(car: String, express: Bool, direction: String, from: Double, to: Double, observedAt: Date, crowding: [CarCrowding]) {
        self.car = car; self.express = express; self.direction = direction; self.from = from; self.to = to
        self.observedAt = observedAt; self.crowding = crowding
    }
}

/// Taoyuan Metro's open feed of its trains (data.gov.tw 179391, Open Government Data License): every train, between
/// which stations it is and how full its cars are, rewritten each minute and about a minute old by then.
public enum AirportLineFeed {
    public static let url = URL(string: "https://opendata.tycg.gov.tw/api/dataset/b03a2548-dfe2-489d-93c5-5f299d1985fa/resource/d089e271-cb18-4be9-8bd8-d85f7e4767a2/download")!
    public static let operatorID = "TYMC"
    /// A train not heard of for longer is left to its timetable.
    static let memory: TimeInterval = 4 * 60

    public static func parse(_ data: Data, serverDate: Date?, receivedAt: Date) throws -> [AirportTrainReport] {
        guard data.count <= 256 * 1024, let rows = try JSONSerialization.jsonObject(with: data) as? [String: Any], rows.count <= 200 else {
            throw FeedError.invalid("Airport line feed shape")
        }
        let clock = ISO8601DateFormatter(), reference = serverDate ?? receivedAt
        return rows.values.compactMap { value -> AirportTrainReport? in
            guard let row = value as? [String: Any], let car = row["CarNo"] as? String, !car.isEmpty, car.count <= 6,
                  let heading = row["Direction"] as? String, let direction = ["S": "0", "N": "1"][heading],
                  let stamp = (row["Datetime"] as? String).flatMap(clock.date(from:)), let place = row["Location"] as? [String: Any] else { return nil }
            let age = reference.timeIntervalSince(stamp)
            guard (-60...memory).contains(age) else { return nil }
            func order(_ key: String) -> Double? { (place[key] as? String).flatMap(Self.order) }
            let from: Double, to: Double
            switch place["Type"] as? String {
            case "Station": guard let at = order("Station") else { return nil }; from = at; to = at
            case "Between_Stations": guard let a = order("From_Station"), let b = order("To_Station"), a != b, (b > a) == (direction == "0") else { return nil }; from = a; to = b
            default: return nil
            }
            let colors = row["Crowding_Color"] as? [String: String] ?? [:]
            let cars = colors.keys.sorted().compactMap { colors[$0].flatMap(CarCrowding.init(color:)) }
            return AirportTrainReport(car: car, express: car.hasPrefix("2"), direction: direction, from: from, to: to,
                observedAt: receivedAt.addingTimeInterval(-max(0, age)), crowding: cars.count == colors.count ? cars : [])
        }.sorted { $0.car < $1.car }
    }
    /// 「A09a」 lies between A9 and A10.
    public static func order(_ code: String) -> Double? {
        var text = code.split(separator: ":").last.map(String.init) ?? ""
        guard text.uppercased().hasPrefix("A") else { return nil }
        text.removeFirst()
        var half = 0.0
        if let last = text.last, last == "a" || last == "A" { text.removeLast(); half = 0.5 }
        return Int(text).map { Double($0) + half }
    }
}

/// Which timetabled train each reported one is, and so how late that one runs.
public struct AirportLineTracker: Sendable {
    public struct Known: Equatable, Sendable {
        public let car: String
        public internal(set) var trainID: String, delay: Double, observedAt: Date, crowding: [CarCrowding]
        var low: Double, high: Double
    }
    public private(set) var trains: [String: Known] = [:]
    /// With a train every quarter of an hour, one further off could as well be the next.
    static let furthest = 7 * 60.0
    /// The feed says a train stands at a station a little before or after it does.
    static let margin = 30.0
    /// A single report moves a train no further than this: now and then one places it a station back.
    static let step = 60.0
    /// Metres along the line of each station number, for the expresses that run through.
    private let along: [(order: Double, meters: Double)]

    public init(network: MetroNetwork) {
        let main = network.patterns.filter { $0.lineID == "metro:TYMC:A" && $0.direction == "0" }.max { $0.stationIDs.count < $1.stationIDs.count }
        var total = 0.0, before: Coordinate?, result: [(order: Double, meters: Double)] = []
        for (id, point) in zip(main?.stationIDs ?? [], main?.stationCoordinates ?? []) {
            if let before { total += before.distance(to: point) }
            before = point
            if let order = AirportLineFeed.order(id) { result.append((order, total)) }
        }
        along = result
    }
    private func meters(_ order: Double) -> Double {
        guard let next = along.firstIndex(where: { $0.order >= order }) else { return along.last?.meters ?? 0 }
        guard next > 0, along[next].order > order else { return along[next].meters }
        let a = along[next - 1], b = along[next]
        return a.meters + (b.meters - a.meters) * (order - a.order) / (b.order - a.order)
    }
    /// Between when and when, in seconds of its service day, a train running to the minute would be where this one is.
    func hours(_ report: AirportTrainReport, of train: ScheduledTrain) -> ClosedRange<Double>? {
        let sign = report.direction == "0" ? 1.0 : -1.0
        let stops = train.stops.compactMap { stop in AirportLineFeed.order(stop.stationID).map { (order: $0 * sign, stop: stop) } }
        guard stops.count == train.stops.count, let first = stops.first, let last = stops.last else { return nil }
        /// When it reaches, and when it leaves, a point of the line.
        func times(_ order: Double) -> (reach: Double, leave: Double)? {
            guard order >= first.order, order <= last.order, let next = stops.firstIndex(where: { $0.order >= order }) else { return nil }
            // Before it sets out it stands at its first stop, for as long as it likes, and so it does at the last.
            if stops[next].order == order {
                return (next == 0 ? -.infinity : stops[next].stop.arrival, next == stops.count - 1 ? .infinity : stops[next].stop.departure)
            }
            let a = stops[next - 1], b = stops[next], start = meters(a.order * sign), span = meters(b.order * sign) - start
            let time = a.stop.departure + (b.stop.arrival - a.stop.departure) * (span == 0 ? 0.5 : (meters(order * sign) - start) / span)
            return (time, time)
        }
        guard let a = times(report.from * sign), let b = times(report.to * sign) else { return nil }
        if report.from == report.to { return a.reach == a.leave ? (a.reach - 20)...(a.leave + 20) : a.reach...a.leave }
        let left = a.leave.isFinite ? a.leave : a.reach, reached = b.reach.isFinite ? b.reach : b.leave
        return left <= reached ? left...reached : nil
    }
    /// The delays that would put this train where it was seen.
    private func delays(_ report: AirportTrainReport, of train: ScheduledTrain) -> ClosedRange<Double>? {
        guard train.direction == report.direction, train.lineID == (report.express ? "metro:TYMC:AE" : "metro:TYMC:A"), let hours = hours(report, of: train) else { return nil }
        let now = report.observedAt.timeIntervalSince(train.midnight)
        return (now - hours.upperBound - Self.margin)...(now - hours.lowerBound + Self.margin)
    }
    private static func nearest(_ value: Double, in range: ClosedRange<Double>) -> Double { min(max(value, range.lowerBound), range.upperBound) }

    public mutating func ingest(_ reports: [AirportTrainReport], schedule: [ScheduledTrain], at date: Date) {
        let byID = Dictionary(schedule.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        trains = trains.filter { date.timeIntervalSince($0.value.observedAt) <= AirportLineFeed.memory && byID[$0.value.trainID] != nil }
        var waiting: [AirportTrainReport] = []
        for report in reports where date.timeIntervalSince(report.observedAt) <= AirportLineFeed.memory {
            guard var known = trains[report.car] else { waiting.append(report); continue }
            guard report.observedAt > known.observedAt else { continue }
            guard let train = byID[known.trainID], let range = delays(report, of: train), abs(Self.nearest(known.delay, in: range)) <= Self.furthest else {
                trains[report.car] = nil; waiting.append(report); continue
            }
            // What was known of the delay still holds, a little less surely every minute.
            let loose = report.observedAt.timeIntervalSince(known.observedAt) * 0.35
            let low = max(known.low - loose, range.lowerBound), high = min(known.high + loose, range.upperBound)
            known.low = low <= high ? low : range.lowerBound; known.high = low <= high ? high : range.upperBound
            let delay = Self.nearest(known.delay, in: known.low...known.high)
            known.delay += min(Self.step, max(-Self.step, delay - known.delay))
            known.observedAt = report.observedAt; known.crowding = report.crowding
            trains[report.car] = known
        }
        // The best fits first, each timetabled train once.
        var taken = Set(trains.values.map(\.trainID))
        let fits = waiting.flatMap { report in schedule.compactMap { train -> (report: AirportTrainReport, train: ScheduledTrain, range: ClosedRange<Double>, cost: Double)? in
            guard !taken.contains(train.id), let range = delays(report, of: train) else { return nil }
            let delay = Self.nearest(0, in: range)
            guard abs(delay) <= Self.furthest else { return nil }
            // Of several that would be on time at the terminus, the one that leaves next.
            let start = abs(report.observedAt.timeIntervalSince(train.midnight) - train.stops[0].departure)
            return (report, train, range, abs(delay) + start * 0.001)
        } }.sorted { ($0.cost, $0.train.id) < ($1.cost, $1.train.id) }
        for fit in fits where trains[fit.report.car] == nil && !taken.contains(fit.train.id) {
            taken.insert(fit.train.id)
            trains[fit.report.car] = Known(car: fit.report.car, trainID: fit.train.id, delay: Self.nearest(0, in: fit.range), observedAt: fit.report.observedAt,
                crowding: fit.report.crowding, low: fit.range.lowerBound, high: fit.range.upperBound)
        }
    }
}

/// What is known, beyond the timetable, of one train of it.
public struct LiveTrainNews: Equatable, Sendable {
    public let lag: TrainLag, observedAt: Date, crowding: [CarCrowding]
    public init(lag: TrainLag, observedAt: Date, crowding: [CarCrowding]) { self.lag = lag; self.observedAt = observedAt; self.crowding = crowding }
    /// Still worth saying 「即時」.
    public func fresh(at date: Date) -> Bool { date.timeIntervalSince(observedAt) <= AirportLineFeed.memory }
}

extension AirportLineTracker {
    /// The news for the map, carrying on from what it draws now.
    public func news(after old: [String: LiveTrainNews], at date: Date) -> [String: LiveTrainNews] {
        Dictionary(trains.values.map { known in
            let before = old[known.trainID]
            // First heard of: straight to where it is.
            let shown = before?.lag.value(at: date) ?? known.delay
            let lag = before.map { $0.lag.to == known.delay ? $0.lag : TrainLag(from: shown, to: known.delay, since: date) } ?? TrainLag(from: known.delay, to: known.delay, since: date)
            return (known.trainID, LiveTrainNews(lag: lag, observedAt: known.observedAt, crowding: known.crowding))
        }, uniquingKeysWith: { a, b in a.observedAt >= b.observedAt ? a : b })
    }
    /// The next train from a platform, when it is one that has been heard of: `departures` are the published minutes of
    /// the day, `running` the trains under way. A published train nobody has reported yet comes at its own time.
    public static func next(from boarding: String, to alighting: String?, lineIDs: Set<String>, direction: String, departures: [Int],
                            running: [RunningTrain], at date: Date) -> (train: RunningTrain, date: Date)? {
        let heard = running.compactMap { value -> (train: RunningTrain, planned: Double, date: Date)? in
            let train = value.train
            guard value.news?.fresh(at: date) == true, lineIDs.contains(train.lineID), train.direction == direction,
                  let index = train.stops.indices.dropLast().first(where: { train.stops[$0].stationID == boarding }),
                  alighting.map({ train.calls(at: $0, after: index) }) ?? true else { return nil }
            return (value, train.stops[index].departure, train.midnight.addingTimeInterval(train.stops[index].departure + (value.news?.lag.to ?? 0)))
        }
        guard let next = heard.filter({ $0.date >= date }).min(by: { $0.date < $1.date }) else { return nil }
        let now = BusServiceWindow.secondsOfDay(at: date)
        let unheard = departures.map { Double($0 * 60) }.first { minute in
            minute >= now && !heard.contains { abs($0.train.train.midnight.addingTimeInterval($0.planned).timeIntervalSince(TaipeiClock.midnight(date)) - minute) <= 90 }
        }
        if let unheard, unheard - now < next.date.timeIntervalSince(date) { return nil }
        return (next.train, next.date)
    }
}

import Foundation

public struct BusHeadway: Equatable, Sendable {
    public let lowerSeconds: Double
    public let upperSeconds: Double
    public init?(published text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value != "9999" else { return nil }
        let values: [Int]
        if value.count == 4, value.allSatisfy(\.isNumber) {
            values = [Int(value.prefix(2))!, Int(value.suffix(2))!]
        } else {
            values = value.components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty }.compactMap(Int.init)
        }
        guard (1...2).contains(values.count), values.allSatisfy({ (1...120).contains($0) }) else { return nil }
        lowerSeconds = Double(values.min()! * 60); upperSeconds = Double(values.max()! * 60)
    }
    public init(lowerSeconds: Double, upperSeconds: Double) {
        self.lowerSeconds = max(60, lowerSeconds); self.upperSeconds = max(self.lowerSeconds, upperSeconds)
    }
    public static func envelope(_ values: [BusHeadway]) -> BusHeadway? {
        guard let lower = values.map(\.lowerSeconds).min(), let upper = values.map(\.upperSeconds).max() else { return nil }
        return BusHeadway(lowerSeconds: lower, upperSeconds: upper)
    }
    public var midpoint: Double { (lowerSeconds + upperSeconds) / 2 }
}

/// How often a bus leaves the first stop between two times of day, in minutes; `end` may lie past midnight.
public struct BusHeadwayBand: Equatable, Sendable {
    public let first: Int
    public let end: Int
    public let headway: BusHeadway
}

public struct BusDayService: Sendable {
    public var window: BusServiceWindow?
    public var headway: BusHeadway?
    public var departures: [Int] = []
    /// The times are for the boarding stop itself (a metro platform), not for the first stop of the route.
    public var atStop = false
    /// The city says this route rests on such a day.
    public var rests = false
    /// The headways by time of day, when they are published so. `headway` is then the one of the time asked for.
    public var bands: [BusHeadwayBand] = []
    /// The ride before the first stop, for the way back of a bus that is published from its terminal only.
    public var approachSeconds = 0.0
    public init(window: BusServiceWindow? = nil, headway: BusHeadway? = nil, departures: [Int] = [], atStop: Bool = false) {
        self.window = window; self.headway = headway; self.departures = departures.sorted(); self.atStop = atStop
    }
    /// Seconds until the first bus of the next service day, once tonight's last one has surely passed a stop
    /// `offset` seconds along the route: a third slower than usual and a quarter of an hour late. A platform's own hours
    /// are kept to the minute. Nil while one may come.
    func closedFor(secondsOfDay time: Double, offset: Double) -> Double? {
        guard let window, window.firstMinute != window.lastMinute else { return nil }
        func ahead(_ from: Double, _ to: Double) -> Double { let gap = (to - from).truncatingRemainder(dividingBy: 86_400); return gap < 0 ? gap + 86_400 : gap }
        let first = Double(window.firstMinute * 60), last = Double(window.lastMinute * 60), since = ahead(last, time)
        guard since <= ahead(last, first), since > (atStop ? 60 : max(0, offset) * 1.33 + 900) else { return nil }
        return ahead(time, first)
    }
    /// Whether another train follows within a quarter of an hour of the one met at this platform: then just missing it
    /// costs minutes, and a change needs no more margin than the walk to the doors.
    func followedSoon(secondsOfDay time: Double) -> Bool {
        guard atStop, let next = departures.firstIndex(where: { Double($0 * 60) >= time }), next + 1 < departures.count else { return false }
        return departures[next + 1] - departures[next] <= 15 && Double(departures[next] * 60) - time <= 900
    }
    /// 「例假日停駛」, 「假日及寒、暑假停駛」 or 「平常日停駛」 as a remark of its own. One about a detour or a single
    /// stop (「繞駛芳蘭路例假日停駛」) says nothing about the route.
    public static func rests(_ notes: [String], holiday: Bool) -> Bool {
        notes.contains { note in
            note.components(separatedBy: CharacterSet(charactersIn: "；;。\n")).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.contains { clause in
                clause.hasSuffix("停駛") && clause.count <= 14 && (holiday ? ["例假日", "假日"] : ["平常日停", "平日停"]).contains(where: clause.hasPrefix)
            }
        }
    }
    public static func publishedDepartures(_ text: String) -> [Int] {
        // Service notes such as "08:00–20:00 繞駛醫院" are not a timetable.
        guard !["繞", "開放", "停靠", "班距", "時段", "區間"].contains(where: text.contains),
              !text.contains("~"), !text.contains("～"), !text.contains("至") else { return [] }
        if text.range(of: "[0-9]:[0-9]{2}\\s*[-–—]\\s*[0-9]", options: .regularExpression) != nil { return [] }
        guard let regex = try? NSRegularExpression(pattern: "(?<![0-9])([0-2]?[0-9]):([0-5][0-9])(?![0-9])") else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        let values = regex.matches(in: text, range: range).compactMap { result -> Int? in
            guard let hours = Range(result.range(at: 1), in: text), let minutes = Range(result.range(at: 2), in: text),
                  let h = Int(text[hours]), let m = Int(text[minutes]), h < 24 else { return nil }
            return h * 60 + m
        }
        return values.count >= 3 ? Array(Set(values)).sorted() : []
    }
}

public struct BusServicePlan: Sendable {
    public var weekday: BusDayService
    public var holiday: BusDayService
    /// Every day of the week from Sunday, when they are published one by one. A public holiday runs as a Sunday.
    public private(set) var week: [BusDayService] = []
    /// Single dates whose own departures are published, by the number of the day.
    var dated: [Int: BusDayService] = [:]
    init(week: [BusDayService]) {
        precondition(week.count == 7)
        weekday = week[3]; holiday = week[0]; self.week = week
    }
    public init(weekday: BusDayService = .init(), holiday: BusDayService = .init()) {
        self.weekday = weekday; self.holiday = holiday
    }
    public func service(at date: Date) -> BusDayService {
        guard !week.isEmpty else { return TransitServiceCalendar.isHoliday(date) ? holiday : weekday }
        let seconds = Int(date.timeIntervalSince1970.rounded(.down)) + 28_800, minute = seconds % 86_400 / 60
        func service(on date: Date, _ day: Int) -> BusDayService {
            if let own = dated[day] { return own }
            // 1 January 1970 was a Thursday.
            let index = (day + 4) % 7
            return week[(1...5).contains(index) && TransitServiceCalendar.isHoliday(date) ? 0 : index]
        }
        var today = service(on: date, seconds / 86_400)
        // In the small hours yesterday's last buses are still under way, also those of a route that rests today.
        if minute < 180 {
            let yesterday = service(on: date.addingTimeInterval(-86_400), seconds / 86_400 - 1)
            let late = yesterday.departures.filter { $0 >= 1_260 }, bands = yesterday.bands.filter { $0.end >= 1_440 + minute }
            if today.rests, !late.isEmpty || !bands.isEmpty { today = yesterday; today.departures = []; today.bands = [] }
            if !late.isEmpty { today.departures = Set(today.departures + late).sorted() }
            today.bands += bands.map { BusHeadwayBand(first: $0.first - 1_440, end: $0.end - 1_440, headway: $0.headway) }
        }
        guard !today.bands.isEmpty else { return today }
        if let now = today.bands.first(where: { $0.first <= minute && minute < $0.end }) { today.headway = now.headway }
        else if let next = today.bands.filter({ $0.first > minute }).min(by: { $0.first < $1.first }) {
            // Between the morning and the evening buses: it opens again.
            today.headway = next.headway
            if let window = today.window { today.window = BusServiceWindow(firstMinute: next.first % 1_440, lastMinute: window.lastMinute) }
        }
        return today
    }
}

public enum WaitingEvidence: String, Sendable { case official, gps, timetable, headway, unknown }
/// A physical bus reaching this boarding stop, measured from the same query time
/// as the official countdown. It is never an identity assigned to the official ETA.
public struct BoardingDeparture: Equatable, Sendable {
    public let seconds: Double
    public let spread: Double
    public init(seconds: Double, spread: Double) { self.seconds = seconds; self.spread = spread }
}
public struct BoardingWait: Equatable, Sendable {
    public let seconds: Double
    public let lowerSeconds: Double
    public let upperSeconds: Double
    public let evidence: WaitingEvidence
    public let missedNext: Bool
    public var departureSeconds: Double? = nil
    /// Service has not begun yet: this waits for the first one of the morning.
    public var untilOpening = false
    public var isEstimated: Bool { evidence == .headway || evidence == .unknown }
    public func arrivalLabel(readyAt: Double, at date: Date = Date()) -> String {
        let remaining = departureSeconds ?? max(0,readyAt)+seconds
        if evidence == .official { return Self.officialLabel(remaining, at: date) }
        if let clock = WaitClock.label(after: remaining, at: date) { return AppText.text("約 %@", clock) }
        return remaining <= 30 ? AppText.text("即將到站") : AppText.text("約 %@ 分",max(1,Int(ceil(remaining/60))))
    }
    /// An official time as every boarding card prints it.
    public static func officialLabel(_ seconds: Double, at date: Date = Date()) -> String {
        WaitClock.label(after: seconds, at: date) ?? (seconds <= 60 ? AppText.text("即將到站") : AppText.minutes(max(1, Int(seconds / 60))))
    }
    /// One number, the one the trip's clocks are built on: 「候車約 2–69 分」 tells a rider nothing.
    public var expectedLabel: String {
        if evidence == .unknown { return AppText.text("候車待確認") }
        return seconds < 30 ? AppText.text("即將可搭") : AppText.minutes(max(1, Int(ceil(seconds / 60))), in: "候車約 %@ 分")
    }
    public var label: String {
        if evidence == .unknown { return AppText.text("候車待確認") }
        let lower = max(1, Int(ceil(lowerSeconds / 60))), upper = max(lower, Int(ceil(upperSeconds / 60)))
        if seconds < 30 { return AppText.text("即將可搭") }
        return upper - lower >= 2 ? AppText.text("候車約 %@–%@ 分", lower, upper) : AppText.minutes(max(1, Int(ceil(seconds / 60))), in: "候車約 %@ 分")
    }
}

public enum BoardingTime {
    /// Arrival is measured from query time; readyAt includes all preceding travel, not just the transfer walk.
    public static func wait(official: Int?, readyAt: Double, buffer: Double,
                            service: BusDayService? = nil, secondsOfDay: Double = 0,
                            boardingOffset: Double = 0, minimumServiceWait: Double = 0,
                            departures: [BoardingDeparture] = []) -> BoardingWait {
        let ready = max(0, readyAt), safe = ready + max(0, buffer)
        if let arrival = official, arrival >= 0, Double(arrival) >= safe {
            let wait = max(0, Double(arrival) - ready)
            return BoardingWait(seconds: wait, lowerSeconds: wait, upperSeconds: wait, evidence: .official,
                missedNext: false, departureSeconds: Double(arrival))
        }
        let missed = official.map { $0 >= 0 && Double($0) < safe } ?? false
        // A reachable official bus always wins. When it has already gone, use a
        // later observed bus before inventing another departure from the headway.
        let serviceOpen = official == nil || official! >= 0
        if serviceOpen, let bus = departures.filter({
            $0.seconds.isFinite && $0.spread.isFinite && $0.spread >= 0 &&
            max(0, $0.seconds - $0.spread) >= safe && (official == nil || $0.seconds > Double(official!) + 60)
        }).min(by: { $0.seconds < $1.seconds }) {
            let wait = bus.seconds - ready
            return BoardingWait(seconds: wait, lowerSeconds: max(buffer, wait - bus.spread),
                upperSeconds: wait + bus.spread, evidence: .gps, missedNext: missed, departureSeconds: bus.seconds)
        }
        if let service, !service.departures.isEmpty {
            // After the last one of the day comes the first one of tomorrow; before it, the last ones of yesterday.
            let today = service.departures.map { Double($0 * 60) + (service.atStop ? 0 : boardingOffset) - secondsOfDay }
            let times = service.atStop ? today : today.map { $0 - 86_400 } + today + today.map { $0 + 86_400 }
            // The bus that is about to leave without the rider is one of these; the next one is the one after it.
            let safe = service.followedSoon(secondsOfDay: secondsOfDay + ready) ? min(safe, ready + 60) : safe
            let gone = missed ? times.min { abs($0 - Double(official!)) < abs($1 - Double(official!)) } : nil
            if let arrival = times.first(where: { $0 >= safe && $0 > (gone ?? -.infinity) }) {
                let wait = arrival - ready
                // The further along the route, the less the time at the first stop says about this one.
                let along = service.atStop ? 0 : max(0, boardingOffset) + service.approachSeconds
                return BoardingWait(seconds: wait, lowerSeconds: max(0, wait - max(60, along * 0.15)), upperSeconds: wait + max(120, along * 0.3),
                    evidence: .timetable, missedNext: missed, untilOpening: service.atStop && service.window == nil)
            }
        }
        // A bus is never guessed from the headway after the last one has gone by.
        let opening = max(0, minimumServiceWait - ready, service?.closedFor(secondsOfDay: secondsOfDay + ready, offset: boardingOffset) ?? 0)
        // Before the first bus of the day: it leaves the first stop on time and may be a little quick to this one.
        if opening > 0, official == nil || official! < 0, service?.headway != nil || service?.window != nil {
            let along = service?.atStop == true ? 0 : max(0, boardingOffset), wait = max(buffer, opening + along * 0.75)
            return BoardingWait(seconds: wait, lowerSeconds: max(buffer, opening + along * 0.6), upperSeconds: max(wait, opening + along * 1.33) + 300,
                evidence: .timetable, missedNext: false, untilOpening: true)
        }
        if let headway = service?.headway {
            if official == nil || official! < 0 {
                let expected = max(buffer, opening, official == -1 ? headway.midpoint : headway.midpoint / 2)
                return BoardingWait(seconds: expected,
                    lowerSeconds: max(buffer, opening, official == -1 ? headway.lowerSeconds : 0),
                    upperSeconds: max(buffer, opening, headway.upperSeconds), evidence: .headway, missedNext: false, untilOpening: opening > 0)
            }
            let first: Double
            if let arrival = official, arrival >= 0 { first = Double(arrival) }
            else { first = ready + max(buffer, headway.midpoint / 2, opening) }
            let later = first < safe ? laterBus(after: first, headway: headway, from: safe) : (seconds: first, spread: 40)
            let expected = max(0, later.seconds - ready), around = max(60, later.spread * 1.5)
            let lower = max(buffer, opening, expected - around), upper = max(lower, opening, expected + around)
            return BoardingWait(seconds: max(expected, lower), lowerSeconds: lower, upperSeconds: upper, evidence: .headway, missedNext: missed)
        }
        // A conservative comparison cost, never a claimed actual departure or an exact arrival clock.
        // Half of the buses nobody says anything about take longer than this.
        let fallback = max(official == -1 ? 1_500 : 1_200, opening, buffer)
        return BoardingWait(seconds: fallback, lowerSeconds: max(buffer, opening, 300),
            upperSeconds: max(opening, fallback + 900), evidence: .unknown, missedNext: missed)
    }
    /// The bus after one that goes without the rider, known by the headway alone: how long until it is there, and by how much
    /// that may be out. Headways are not kept to the second, so a bus expected a minute before the rider is at the stop may
    /// still be caught, and one expected a minute after may not. Counted as if they were, a wait of two minutes became one of
    /// sixteen from one second to the next, and the best way with it.
    static func laterBus(after first: Double, headway: BusHeadway, from safe: Double) -> (seconds: Double, spread: Double) {
        let gap = headway.midpoint, uneven = (headway.upperSeconds - headway.lowerSeconds) / 3
        let count = max(1, Int(ceil((safe - first) / gap)))
        var left = 1.0, mean = 0.0, square = 0.0
        func add(_ share: Double, _ seconds: Double, _ variance: Double) { mean += share * seconds; square += share * (variance + seconds * seconds) }
        for index in max(1, count - 2)...(count + 4) {
            let due = first + Double(index) * gap, spread = max(40, uneven * Double(index).squareRoot()), late = (safe - due) / spread
            guard late < 4 else { continue }
            let caught = late < -4 ? 1 : 0.5 * erfc(late / 2.0.squareRoot())
            // Where it is caught, it came on the late side.
            let side = late < -4 ? 0 : exp(-late * late / 2) / (2 * Double.pi).squareRoot() / caught
            add(left * caught, due + spread * side, spread * spread * max(0, 1 + late * side - side * side))
            left *= 1 - caught
            if left < 0.001 { break }
        }
        add(left, first + Double(count + 5) * gap, 0)
        return (mean, max(0, square - mean * mean).squareRoot())
    }
}

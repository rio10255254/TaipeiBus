import Foundation

/// A bicycle connects the rider to transit. Longer or repeated rentals remain
/// inspectable alternatives, rather than displacing a practical transit journey.
public enum TransitBikePolicy {
    public static let maximumFeederMeters = 2_000.0
    public static let maximumFeederRideSeconds = 600.0
    /// Candidate distances are conservative detours. Keep some room until real
    /// cycling directions replace them; only verified legs decide recommendation.
    public static let maximumFeederSearchMeters = 2_500.0
    public static func feederPreferences(_ source: LiveSettings.Planning) -> LiveSettings.Planning {
        var value = source
        value.bikeMaximumRideMeters = min(value.bikeMaximumRideMeters,maximumFeederSearchMeters)
        return value
    }
    public static func isLocalFeeder(_ connection: BikeConnection) -> Bool {
        connection.rideMeters.isFinite && connection.rideSeconds.isFinite &&
            connection.rideMeters <= maximumFeederMeters && connection.rideSeconds <= maximumFeederRideSeconds
    }
    public static func isFeederCandidate(_ connection: BikeConnection) -> Bool {
        connection.rideMeters.isFinite && connection.rideSeconds.isFinite &&
            connection.rideMeters <= 3_000 && connection.rideSeconds <= 900
    }
    public static func isTransitLed(transitSeconds: Double, rideSeconds: [Double], rideMeters: [Double]) -> Bool {
        if rideSeconds.isEmpty { return true }
        guard rideSeconds.count == 1, rideSeconds.count == rideMeters.count,
              transitSeconds.isFinite, transitSeconds > 0,
              rideSeconds.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= maximumFeederRideSeconds }),
              rideMeters.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= maximumFeederMeters }) else { return false }
        return rideSeconds.reduce(0,+) <= max(300,transitSeconds)
    }
}

/// Walking all the way, beside what runs.
public enum WholeWalk {
    /// The turns of the streets and an unhurried pace, as the planner counts its other walks.
    public static func seconds(meters: Double) -> Double { meters * 1.25 / 1.2 }
    public static let longest = 5_000.0
    /// Nearby always. Further off, up to an hour and a half, only where everything that runs takes longer still.
    public static func offered(meters: Double, nearby: Double, quickestRide: Double?) -> Bool {
        meters <= max(nearby, 2_000) || (meters <= longest && seconds(meters: meters) <= quickestRide ?? .infinity)
    }
    /// Rides with as much walking around them as the whole way has are no help, as long as others are.
    static func spared(_ trips: [TransitTrip], from origin: Coordinate, to destination: Coordinate) -> [TransitTrip] {
        let whole = seconds(meters: origin.distanceOnFoot(to: destination))
        let helpful = trips.filter { !$0.bikeConnections.isEmpty || $0.planningWalkSeconds.reduce(0, +) < whole }
        return helpful.isEmpty ? trips : helpful
    }
}

/// One preference model for transit, direct cycling and walking. These costs never
/// become minutes on an arrival clock.
public enum JourneyPreferenceCost {
    public static func score(elapsed: Double, walking: Double, waiting: Double, transfers: Int,
                             rentals: Int, unknownWaits: Int, supplyRisk: Double = 0,
                             preferences: LiveSettings.Planning = .init()) -> Double {
        guard elapsed.isFinite, walking.isFinite, waiting.isFinite, supplyRisk.isFinite else { return .infinity }
        return max(0, elapsed) + max(0, walking) * max(0, preferences.walkingWeight - 1 + 0.35) +
            max(0, waiting) * (preferences.waitingWeight - 1) +
            Double(max(0, transfers)) * preferences.effectiveTransferPenaltySeconds +
            Double(max(0, rentals)) * TripRanking.rentalConvenienceSeconds +
            Double(max(0, unknownWaits)) * 180 + max(0, supplyRisk)
    }
}

public struct JourneyChoice: Sendable {
    public let id: String
    public let group: String
    public let elapsed: Double
    public let walking: Double
    public let transfers: Int
    public let rentals: Int
    public let unknownWaits: Int
    public let supplyRisk: Double
    public private(set) var score: Double
    public let transitLed: Bool
    /// Train fares in NT$, when every train of the trip has one; shown when two trips differ in it.
    public let fare: Int?
    /// Seconds a rider would give for what the trip costs: seats on 高鐵 and 對號快車, and any taxi.
    public let expense: Double
    /// Rides a coach from city to city: the slow and cheap way, weighed against a train's fare as well as its time.
    public let coach: Bool
    /// The line of that coach. The same coach reached by another feeder bus is hardly another choice.
    public let trunk: String?
    /// The stops it goes between (`TransitTrip.corridorID`), and where it cycles: another bus between the same ones is not
    /// another choice, a bicycle to the stop is.
    public let corridor: String?
    /// Its last bus and where that is left (`TransitTrip.endingID`).
    public let ending: String?
    /// The lines on its card (`TransitTrip.linesID`), and where it cycles.
    public let lines: String?
    /// Its first bus is about to leave: counted in `score`, never in a time that is shown.
    public private(set) var hurry: TripRanking.Haste?
    /// A change of buses that may well fail, counted in the same way.
    public let change: TripRanking.Haste?
    public var haste: Double { (hurry?.seconds ?? 0) + (change?.seconds ?? 0) }
    var rushed: Bool { hurry?.presses == true }
    var tight: Bool { change?.presses == true }
    /// The time its card prints: everything, or the travel alone while a wait on it is unknown.
    let shown: Double
    /// Needs a car or taxi for a part of the way.
    public let drives: Bool
    /// A taxi taken by choice, where transit goes too: offered beside the others, and never what they are measured by.
    public let hailed: Bool
    /// Time at home before setting out, counted in `elapsed`: hours for a trip of the next morning.
    public let idle: Double
    public init(id: String, group: String, elapsed: Double, walking: Double, waiting: Double,
                transfers: Int, rentals: Int, unknownWaits: Int, supplyRisk: Double = 0,
                preferences: LiveSettings.Planning = .init(), transitLed: Bool = true,
                fare: Int? = nil, expense: Double = 0, coach: Bool = false, trunk: String? = nil, corridor: String? = nil, ending: String? = nil, lines: String? = nil,
                drives: Bool = false, hailed: Bool = false, idle: Double = 0, haste: TripRanking.Haste? = nil, change: TripRanking.Haste? = nil) {
        self.lines = lines; self.corridor = corridor; self.ending = ending
        self.coach = coach; self.trunk = trunk; self.drives = drives; self.hailed = hailed; self.idle = max(0, idle); self.fare = fare; self.expense = max(0, expense)
        self.id = id; self.group = group; self.elapsed = elapsed; self.walking = walking
        self.transfers = transfers; self.rentals = rentals; self.unknownWaits = unknownWaits; self.supplyRisk = supplyRisk
        shown = unknownWaits > 0 && elapsed.isFinite ? max(0, elapsed - waiting - self.idle) : elapsed
        self.transitLed = transitLed
        score = JourneyPreferenceCost.score(elapsed: elapsed, walking: walking, waiting: waiting,
            transfers: transfers, rentals: rentals, unknownWaits: unknownWaits, supplyRisk: supplyRisk, preferences: preferences) + max(0, expense) + (haste?.seconds ?? 0) + (change?.seconds ?? 0)
        hurry = haste; self.change = change
    }
    /// Another bus from the same stop to the same stop takes the rider as well: only the wait for that one is lost then.
    func weighed(beside others: [JourneyChoice]) -> JourneyChoice {
        guard let hurry else { return self }
        let next = others.filter { $0.id != id && $0.corridor != nil && $0.corridor == corridor && $0.rentals <= rentals && $0.unknownWaits <= unknownWaits &&
            ($0.hurry?.chance ?? 0) < hurry.chance }.map { max(0, $0.elapsed - elapsed) }.min()
        var value = self
        value.hurry = .init(chance: hurry.chance, cost: min(hurry.cost, next ?? .infinity)); value.score += value.haste - haste
        return value
    }
}

public enum JourneyChoiceRanking {
    /// How many more minutes `choice` shows than `other`: the difference between the two times as the
    /// cards print them, so a rider who subtracts one from the other gets the same number. A card whose wait nobody knows
    /// prints the travel alone: 「慢 55 分」 stood under 46 minutes, beside a route of 43.
    static func shownDifference(_ choice: JourneyChoice, _ other: JourneyChoice) -> Int {
        guard choice.elapsed.isFinite, other.elapsed.isFinite, alike(choice, other) else { return 0 }
        return Int(ceil(max(0, choice.shown) / 60)) - Int(ceil(max(0, other.shown) / 60))
    }
    /// Whether both cards print the same kind of time: with the waiting, or without.
    private static func alike(_ choice: JourneyChoice, _ other: JourneyChoice) -> Bool { (choice.unknownWaits == 0) == (other.unknownWaits == 0) }
    public static func reason(for choice: JourneyChoice, comparedTo other: JourneyChoice) -> String? {
        let extra = alike(choice, other) ? choice.shown - other.shown : 0
        if other.rushed, !choice.rushed, extra > -120 { return AppText.text("不用趕車") }
        if other.tight, !choice.tight, choice.transfers > 0, extra > -120 { return AppText.text("轉車不趕") }
        if choice.transfers < other.transfers {
            if extra > 90, extra <= 300 {
                if AppLanguage.current == .english, other.transfers-choice.transfers == 1 {
                    return AppText.text("多花 %@ 分，少一次轉乘", shownDifference(choice, other))
                }
                return AppText.text("多花 %@ 分，少轉乘 %@ 次", shownDifference(choice, other), other.transfers - choice.transfers)
            }
            if AppLanguage.current == .english, other.transfers-choice.transfers == 1 { return AppText.text("少一次轉乘") }
            return AppText.text("少轉乘 %@ 次", other.transfers - choice.transfers)
        }
        if choice.rentals == 1, other.rentals > 1 { return AppText.text("只需借還一次") }
        if choice.rentals == 0, other.rentals > 0 { return AppText.text("不用借還車") }
        let foot = other.walking - choice.walking
        if foot >= 120 { return AppText.text("少走 %@ 分", Int((foot / 60).rounded())) }
        if extra <= -120 { return AppText.text("快約 %@ 分", -shownDifference(choice, other)) }
        return choice.unknownWaits < other.unknownWaits ? AppText.text("等車時間較確定") : nil
    }
    /// The least time a bike rental must save to be recommended over a route without one.
    public static let rentalSaving = 300.0
    /// How much longer a walk the route without a rental may ask for and still be recommended.
    public static let rentalWalkAllowance = 900.0
    /// A wait nobody can predict counts as this much longer when weighing a rental against it,
    /// the same allowance the ranking score gives it.
    public static let unknownWaitAllowance = 180.0
    /// What an alternative gains and what it costs compared with the recommended route, the way a
    /// rider weighs them: 「快 2 分，要借還 YouBike」「少走 12 分，慢 3 分」. Nil when nothing differs enough.
    public static func tradeoff(for choice: JourneyChoice, versus recommended: JourneyChoice) -> String? {
        func minutes(_ seconds: Double) -> Int { seconds.isFinite ? Int((seconds / 60).rounded()) : 0 }
        // A trip of the morning is not hours slower than one of tonight: it says itself when it leaves.
        let tomorrow = choice.idle > 0 && recommended.idle == 0
        let faster = tomorrow ? 0 : shownDifference(recommended, choice)
        let lessWalk = minutes(recommended.walking - choice.walking)
        var gains: [String] = [], costs: [String] = []
        // Between two trains the fare is what the time is weighed against.
        let saved = recommended.fare.flatMap { theirs in choice.fare.map { theirs - $0 } } ?? 0
        if saved >= 50 { gains.append(AppText.text("省 %@ 元", saved)) }
        if recommended.hailed, !choice.hailed { gains.append(AppText.text("不用搭計程車")) }
        // A transfer or a rental is named first.
        if choice.transfers < recommended.transfers {
            gains.append(choice.transfers == 0 ? AppText.text("不用轉乘") : AppText.text("少轉乘 %@ 次", recommended.transfers - choice.transfers))
        }
        if choice.rentals == 0, recommended.rentals > 0 { gains.append(AppText.text("不用借還車")) }
        if recommended.rushed, !choice.rushed { gains.append(AppText.text("不用趕車")) }
        if recommended.tight, !choice.tight, choice.transfers > 0 { gains.append(AppText.text("轉車不趕")) }
        // Time leads; walking is named first only when it differs at least twice as much.
        func timeFirst(_ minutes: Int, _ walk: Int) -> Bool { minutes >= 2 && walk < minutes * 2 }
        let timeGains = [(faster, span("快", faster)), (lessWalk, AppText.text("少走 %@ 分", lessWalk))].filter { $0.0 >= 2 }
        gains += timeFirst(faster, lessWalk) ? timeGains.map(\.1) : timeGains.reversed().map(\.1)
        if choice.unknownWaits < recommended.unknownWaits { gains.append(AppText.text("等車時間較確定")) }
        if choice.rentals > recommended.rentals {
            costs.append(choice.rentals - recommended.rentals == 1 ? AppText.text("要借還 YouBike") : AppText.text("借還 %@ 次", choice.rentals - recommended.rentals))
        }
        if choice.transfers > recommended.transfers { costs.append(AppText.text("多轉乘 %@ 次", choice.transfers - recommended.transfers)) }
        let timeCosts = [(-faster, span("慢", -faster)), (-lessWalk, AppText.text("多走 %@ 分", -lessWalk))].filter { $0.0 >= 2 }
        costs += timeFirst(-faster, -lessWalk) ? timeCosts.map(\.1) : timeCosts.reversed().map(\.1)
        if choice.hailed, !recommended.hailed, choice.group != "taxi" { costs.insert(AppText.text("要搭計程車"), at: 0) }
        if choice.tight, !recommended.tight { costs.insert(AppText.text("轉車很趕"), at: 0) }
        if choice.rushed, !recommended.rushed { costs.insert(AppText.text("這班車要趕"), at: 0) }
        // A wait with no timetable or live estimate is why an otherwise equal route is not first.
        if choice.unknownWaits > recommended.unknownWaits { costs.append(AppText.text("等車時間不確定")) }
        if saved <= -50 { costs.insert(AppText.text("貴 %@ 元", -saved), at: 0) }
        guard let gain = gains.first else { return nil }
        // A saving on the fare is paid in time, whatever else differs.
        guard let cost = saved >= 50 && faster <= -10 ? span("慢", -faster) : costs.first else { return gain }
        return AppText.text("%@，%@", gain, cost)
    }
    /// 「慢 8 分」, 「慢 2 小時 24 分」.
    private static func span(_ word: String, _ minutes: Int) -> String {
        guard minutes >= 60 else { return AppText.text(word + " %@ 分", minutes) }
        return AppText.text(word + " %@ 小時 %@ 分", minutes / 60, minutes % 60)
    }
    /// The one thing a better route is announced with: the time it saves, otherwise its first gain.
    /// Nil when the two differ too little to interrupt anyone.
    public static func headline(for choice: JourneyChoice, versus other: JourneyChoice) -> String? {
        let saved = shownDifference(other, choice)
        if saved >= 2 { return span("快", saved) }
        if other.rushed, !choice.rushed { return AppText.text("不用趕車") }
        if other.tight, !choice.tight, choice.transfers > 0 { return AppText.text("轉車不趕") }
        if choice.transfers < other.transfers {
            return choice.transfers == 0 ? AppText.text("不用轉乘") : AppText.text("少轉乘 %@ 次", other.transfers - choice.transfers)
        }
        if choice.rentals == 0, other.rentals > 0 { return AppText.text("不用借還車") }
        let foot = other.walking - choice.walking
        if foot >= 120 { return AppText.text("少走 %@ 分", Int((foot / 60).rounded())) }
        if choice.unknownWaits < other.unknownWaits { return AppText.text("等車時間較確定") }
        // The usual wait is in the count, and this one may be longer: worth a look, and no promise of minutes.
        return !alike(choice, other) && choice.elapsed + unknownWaitAllowance + 120 <= other.elapsed ? AppText.text("可能較快") : nil
    }
    /// What a taxi has to save before it stands first: transit that takes this much longer, or that runs again only
    /// in the morning, is hardly a way there.
    public static let taxiSaving = 2_700.0
    /// Taxis are ranked after everything else: they win nearly every comparison of time, walking and transfers, so
    /// among the others they would push out what most riders look for.
    /// `listed` are the routes on the screen, the recommended one first: with every answer from the buses a few seconds
    /// change, and two ways as quick as each other are not to take turns at being recommended.
    public static func recommended(_ unweighed: [JourneyChoice], listed: [String] = []) -> [String] {
        let choices = weighed(unweighed)
        let taxis = choices.filter { $0.hailed && $0.score.isFinite && $0.elapsed.isFinite && $0.elapsed >= 0 }
            .sorted { ($0.score, $0.elapsed, $0.id) < ($1.score, $1.elapsed, $1.id) }
        var result = transit(choices.filter { !$0.hailed }, listed: listed)
        guard let taxi = taxis.first else { return result }
        guard let best = choices.first(where: { $0.id == result.first }) else { return taxis.map(\.id) }
        if taxi.score < best.score, taxi.elapsed <= best.elapsed - taxiSaving {
            result.insert(taxi.id, at: 0)
        } else if let part = taxis.first(where: { $0.group != "taxi" }), part.elapsed <= best.elapsed - TaxiConnections.worthwhile {
            // A taxi to the metro is worth a place among the first three.
            result.insert(part.id, at: min(2, result.count))
        }
        return result + taxis.map(\.id).filter { !result.contains($0) }
    }
    public static func weighed(_ choices: [JourneyChoice]) -> [JourneyChoice] { choices.map { $0.weighed(beside: choices) } }
    /// How long a route may take to be listed beside one of `fastest` seconds.
    public static func longest(beside fastest: Double) -> Double { fastest + max(900, fastest * 0.3) }
    /// What another route has to spare before it takes the place of one already shown.
    static let steady = 90.0
    /// Routes this close to each other in score are about as good.
    static let asGood = 180.0
    /// Walks this close to each other are equally short to whoever walks them.
    static let sameWalk = 180.0
    /// What the same lines taken between other stops have to spare, in time or on foot, to be listed again.
    static let worthAnother = 300.0
    /// Preserve meaningful time/effort/reliability tradeoffs across every travel mode.
    private static func transit(_ choices: [JourneyChoice], listed: [String]) -> [String] {
        func held(_ choice: JourneyChoice) -> Double { listed.contains(choice.id) ? steady : 0 }
        // One more bus has to be worth the change: it does not stand beside a simpler trip that takes no longer and asks for a
        // few minutes more on foot. Least of all does riding a stop or two first only to meet the very bus of the simpler trip.
        let ordered = choices.filter { a in
            a.ending == nil || !choices.contains { b in
                let same = b.ending == a.ending
                return b.transfers < a.transfers && b.transitLed && !b.drives && b.rentals <= a.rentals && b.unknownWaits <= a.unknownWaits && b.expense <= a.expense && b.haste <= a.haste + 60 &&
                    b.elapsed <= a.elapsed + (same ? 60 : 0) && b.walking <= a.walking + (same ? 360 : 240)
            }
        }.filter { $0.score.isFinite && $0.elapsed.isFinite && $0.elapsed >= 0 }.sorted {
            let first = $0.score - held($0), second = $1.score - held($1)
            if first != second { return first < second }
            if $0.elapsed != $1.elapsed { return $0.elapsed < $1.elapsed }
            return $0.id < $1.id
        }
        guard var best = ordered.first(where: \.transitLed) ?? ordered.first else { return [] }
        // The recommended route keeps its place until another one is really better, not only sorted before it.
        let leader = ordered.first { $0.id == listed.first && $0.transitLed }
        if let leader, leader.score < best.score + steady, best.rentals == 0 || leader.rentals > 0 { best = leader }
        // Renting a bike has to earn the top place with time, not only by replacing a walk at the
        // same pace: the best route without a rental is recommended unless the rental saves at least
        // five minutes (or a tenth of the trip), or that route would mean a much longer walk. A wait
        // nobody can predict counts as three minutes longer, so a direct bus without a timetable is
        // weighed fairly instead of falling back to a slower route with a transfer. The cycling route
        // stays in the list, labelled with what it gains and costs.
        // Of several about as good without a rental, and with no more changes, each counts: measured against the best of
        // them alone, the bicycle came and went with every second that put another one first.
        if best.rentals > 0 {
            let plains = ordered.filter { $0.rentals == 0 && $0.transitLed }, good = plains.min { $0.score < $1.score }
            func stands(_ plain: JourneyChoice) -> Bool {
                let spare = plain.id == leader?.id ? steady : (leader?.rentals ?? 0) > 0 ? -steady : 0
                guard let good, plain.transfers <= good.transfers, plain.score <= good.score + asGood + spare else { return false }
                return plain.walking <= best.walking + rentalWalkAllowance &&
                    plain.elapsed + plain.haste + unknownWaitAllowance * Double(max(0, plain.unknownWaits - best.unknownWaits)) - best.elapsed - best.haste
                        < max(rentalSaving, plain.elapsed * 0.1) + spare
            }
            if let plain = plains.first(where: { $0.id == leader?.id && stands($0) }) ?? plains.first(where: stands) { best = plain }
        }
        let frontier = ordered.filter { a in
            !ordered.contains { b in
                b.id != a.id && b.elapsed <= a.elapsed && b.walking <= a.walking && b.transfers <= a.transfers &&
                b.rentals <= a.rentals && b.unknownWaits <= a.unknownWaits && b.supplyRisk <= a.supplyRisk && b.expense <= a.expense &&
                (!b.drives || a.drives) && b.haste <= a.haste + 60 &&
                (b.elapsed < a.elapsed - max(30, held(a)) || b.walking < a.walking - 30 || b.transfers < a.transfers ||
                 b.rentals < a.rentals || b.unknownWaits < a.unknownWaits || b.supplyRisk < a.supplyRisk - 30)
            }
        }
        let fastest = ordered.min { $0.elapsed < $1.elapsed }!
        // A slower train that costs less was already weighed against the faster one (RailPlanner.offers).
        // Of the coaches only the best one is offered so, and none that takes three times as long.
        let coach = frontier.first { $0.coach && $0.expense < fastest.expense && $0.elapsed <= fastest.elapsed * 3 }?.id
        // Staying in one seat is worth a longer ride: five minutes for every change the quickest way asks for.
        var reasonable = frontier.filter { $0.elapsed <= longest(beside: fastest.elapsed) + 300 * Double(max(0, fastest.transfers - $0.transfers)) || ($0.fare != nil && $0.expense < fastest.expense) || $0.id == coach }
        // The same lines between other stops read as the same card twice. The best of them stands for all, but for one that
        // spares a real walk, or time.
        func repeats(_ choice: JourneyChoice, _ shown: JourneyChoice) -> Bool {
            shown.lines != nil && shown.lines == choice.lines && shown.rentals <= choice.rentals && shown.unknownWaits <= choice.unknownWaits &&
                choice.elapsed > shown.elapsed - worthAnother && choice.walking > shown.walking - worthAnother
        }
        reasonable = reasonable.reduce(into: []) { kept, choice in if !kept.contains(where: { repeats(choice, $0) }) { kept.append(choice) } }
        var result: [JourneyChoice] = []
        func append(_ choice: JourneyChoice?) {
            guard let choice, !result.contains(where: {
                $0.id == choice.id || ($0.group == choice.group && abs($0.elapsed - choice.elapsed) <= 120 &&
                    abs($0.walking - choice.walking) <= 300 && $0.rentals == choice.rentals &&
                    $0.unknownWaits == choice.unknownWaits && abs($0.supplyRisk - choice.supplyRisk) <= 30) ||
                    ($0.corridor != nil && $0.corridor == choice.corridor && $0.rentals == choice.rentals && $0.unknownWaits <= choice.unknownWaits) ||
                    repeats(choice, $0) ||
                    ($0.trunk != nil && $0.trunk == choice.trunk && $0.rentals <= choice.rentals && $0.unknownWaits <= choice.unknownWaits &&
                    choice.transfers >= $0.transfers && choice.elapsed > $0.elapsed - worthAnother && choice.walking > $0.walking - worthAnother)
            }) else { return }
            result.append(choice)
        }
        append(best)
        // Not everyone has a car or gets a taxi there: the way without one stands beside it.
        if best.drives { append(ordered.first { !$0.drives && $0.transitLed && $0.elapsed <= best.elapsed * 3 }) }
        // Nor does everyone ride a bicycle: the best way without one is kept, even where it takes a good while longer.
        if best.rentals > 0 { append(ordered.first { $0.rentals == 0 && !$0.drives && $0.transitLed && $0.elapsed <= best.elapsed * 2 }) }
        // Beside a coach stands the best train, as the coach does beside the trains: one seat and no traffic, for a little longer.
        // At night it is the morning's: hours asleep at home are not hours on the way.
        if best.coach { append(ordered.first { !$0.coach && $0.fare != nil && $0.transitLed && $0.drives == best.drives && $0.elapsed - $0.idle <= (best.elapsed - best.idle) * 1.6 }) }
        if fastest.transitLed, fastest.elapsed < best.elapsed - 60 { append(fastest) }
        let led = reasonable.filter(\.transitLed)
        // The least walking, but not for the last minute of it: a bus nine minutes slower stood above the next one for 80 metres.
        if let least = led.map(\.walking).min() { append(led.first { $0.walking <= least + sameWalk }) }
        append(led.min { $0.transfers < $1.transfers })
        append(led.min { $0.rentals < $1.rentals })
        for choice in led { append(choice) }
        if !fastest.transitLed, fastest.elapsed < best.elapsed - 60 { append(fastest) }
        for choice in reasonable where !choice.transitLed { append(choice) }
        return result.map(\.id)
    }
}

public enum ConnectionTiming {
    /// Station access and the actual transfer walk are already in the route. Only the
    /// boarding margin goes here; it chooses a reachable departure without inventing time.
    public static func buffer(first: Bool, walking: Double, from: TransportMode? = nil,
                              to: TransportMode = .bus, internalTransfer: Bool = false,
                              samePlatform: Bool = false, previousSpread: Double = 0) -> Double {
        if first { return walking < 30 ? 0 : 60 }
        let base: Double = internalTransfer ? (samePlatform ? 30 : 60) : 90
        let uncertainty = previousSpread.isFinite ? min(90, max(0, previousSpread - 60) * 0.5) : 90
        return base + uncertainty
    }
    public static func buffers(for trip: TransitTrip, walking: [Double], ridingSpreads: [Double] = []) -> [Double] {
        buffers(rides: trip.rides, walking: walking, transferDistances: trip.transferDistances, ridingSpreads: ridingSpreads)
    }
    public static func buffers(rides: [TransitRide], walking: [Double], transferDistances: [Double], ridingSpreads: [Double] = []) -> [Double] {
        rides.indices.map { index in
            let previous = index > 0 ? rides[index - 1] : nil
            let ride = rides[index]
            let internalWalk = index > 0 && previous?.route.mode != .bus && ride.route.mode != .bus &&
                transferDistances.indices.contains(index - 1) && transferDistances[index - 1] < 1
            return buffer(first: index == 0, walking: walking.indices.contains(index) ? walking[index] : 0,
                from: previous?.route.mode, to: ride.route.mode, internalTransfer: internalWalk,
                samePlatform: previous?.alighting.stationID == ride.boarding.stationID,
                previousSpread: index > 0 && ridingSpreads.indices.contains(index - 1) ? ridingSpreads[index - 1] : 0)
        }
    }
}

public struct JourneySearchBudget: Sendable {
    public let candidates: Int
    public let verification: Int
    public let labels: Int
    public init(distance: Double, cycling: Bool) {
        candidates = distance > 10_000 ? 72 : distance > 3_000 || cycling ? 54 : 36
        verification = distance > 10_000 ? 30 : distance > 3_000 || cycling ? 24 : 18
        labels = cycling ? 6 : 4
    }
}

public enum JourneyRevisionPolicy {
    /// A useful improvement, not a stream of one-minute suggestions. An unusable rental
    /// can justify a replacement even when it cannot promise an earlier arrival.
    public static func shouldOffer(current: Double, alternative: Double, currentUsable: Bool) -> Bool {
        guard current.isFinite, alternative.isFinite, current >= 0, alternative > 0 else { return false }
        if !currentUsable { return alternative <= current + 900 }
        return current - alternative >= max(240, current * 0.12)
    }
}

import Foundation

/// A comparison model, not a timetable or a promised arrival time.
public struct TripAssessment: Sendable {
    public let score: Double
    public let elapsedSeconds: Double
    public let walkingSeconds: Double
    public let waitingSeconds: Double
    public let missedFirstArrival: Bool
    public let uncertainWaits: Int
    public let unavailable: Bool
    public let waits: [BoardingWait]
    public let lowerSeconds: Double
    public let upperSeconds: Double
    /// Arrival range including how much each ride itself may run early or late. The
    /// waiting bounds above stay separate so that waits are not widened by ride time.
    public let earliestSeconds: Double
    public let latestSeconds: Double
    public let referenceDate: Date
    /// Time before setting out for a train that leaves much later. Inside every total here, in none of the waits.
    public private(set) var heldSeconds = 0.0
    /// The first timetabled train of the trip.
    public fileprivate(set) var trainIndex: Int? = nil
    /// The ride the rider can wait for at home: the train, or a first bus or metro that is long in coming.
    var anchorIndex: Int? {
        if let trainIndex { return trainIndex }
        guard let first = waits.first, first.evidence != .unknown, heldSeconds + first.seconds >= TripRanking.homeWait(first) else { return nil }
        return 0
    }
    /// Hours spent at a stop on the way: a night bus into town, then the rest of the night until the first morning bus.
    public var strandedSeconds: Double {
        waits.enumerated().reduce(0) { $0 + ($1.offset > 0 && $1.offset != trainIndex && $1.element.seconds >= TripRanking.longWait ? $1.element.seconds : 0) }
    }
    /// The waits without the time at home.
    public var waitingOnTheWay: Double {
        waitingSeconds - (anchorIndex.map { max(0, waits[$0].seconds - ($0 == trainIndex ? 120 : TripRanking.firstRideMargin)) } ?? 0)
    }
    /// Time at home before the first bus or metro of the morning. Zero for a trip that starts now, or waits for a train.
    public var morningSeconds: Double { trainIndex == nil && anchorIndex != nil ? heldSeconds + waitingSeconds - waitingOnTheWay : 0 }
    /// The same trip, set out on `seconds` later than it is asked for.
    func held(_ seconds: Double, from date: Date) -> TripAssessment {
        var value = TripAssessment(score: score + seconds, elapsedSeconds: elapsedSeconds + seconds, walkingSeconds: walkingSeconds,
            waitingSeconds: waitingSeconds, missedFirstArrival: missedFirstArrival, uncertainWaits: uncertainWaits, unavailable: unavailable,
            waits: waits.map { wait in
                BoardingWait(seconds: wait.seconds, lowerSeconds: wait.lowerSeconds, upperSeconds: wait.upperSeconds, evidence: wait.evidence,
                             missedNext: wait.missedNext, departureSeconds: wait.departureSeconds.map { $0 + seconds }, untilOpening: wait.untilOpening)
            }, lowerSeconds: lowerSeconds + seconds, upperSeconds: upperSeconds + seconds,
            earliestSeconds: earliestSeconds + seconds, latestSeconds: latestSeconds + seconds, referenceDate: date)
        value.heldSeconds = seconds; value.trainIndex = trainIndex
        return value
    }
    public var unknownWaits: Int { waits.filter { $0.evidence == .unknown }.count }
    public var travelSeconds: Double { elapsedSeconds - waitingSeconds - heldSeconds }
}

public enum TripRanking {
    /// A convenience preference only, never added to the displayed travel or arrival time.
    /// A second rental is another decision and another station to depend on.
    public static let rentalConvenienceSeconds = 120.0
    /// Missing headways must carry a waiting cost instead of making a connection free.
    /// These fallback seconds are used for comparison only and never shown as official ETAs.
    public static func assess(riding: [Double], walking: [Double], arrivals: [Int?],
                              preferences: LiveSettings.Planning = .init(), minimumServiceWaits: [Double] = [],
                              services: [BusDayService?] = [], boardingOffsets: [Double] = [],
                              ridingSpreads: [Double] = [],
                              at date: Date = Date(), serviceTimeOfDay: Double? = nil, cyclingSeconds: Double = 0,
                              rentalCount: Int = 0, boardingBuffers: [Double] = [], supplyRisk: Double = 0,
                              departures: [[BoardingDeparture]] = [], trains: [Date?] = []) -> TripAssessment {
        precondition(walking.count == riding.count + 1 && arrivals.count == riding.count)
        let walks = walking.map { max(0, $0) }
        var elapsed = 0.0, lower = 0.0, upper = 0.0, waiting = 0.0, unknown = 0, missed = false, spread = 0.0
        var waits: [BoardingWait] = []
        let timeOfDay = serviceTimeOfDay ?? BusServiceWindow.secondsOfDay(at: date)
        var unavailable = false, overnight = false
        for index in riding.indices {
            elapsed += walks[index]
            lower += walks[index]; upper += walks[index]
            // A timetabled train leaves when it leaves: the ride is on that one or not at all.
            if trains.indices.contains(index), let departure = trains[index]?.timeIntervalSince(date) {
                if elapsed > departure + 30 { unavailable = true; if index == 0 { missed = true } }
                let ride = max(0, riding[index]), wait = max(0, departure - elapsed)
                waits.append(BoardingWait(seconds: wait, lowerSeconds: max(0, departure - upper), upperSeconds: max(0, departure - lower),
                    evidence: .timetable, missedNext: false, departureSeconds: departure))
                waiting += wait; elapsed = max(elapsed, departure) + ride; lower = elapsed; upper = elapsed; spread = 0
                continue
            }
            // The last bus of tonight has gone: no news for one boarded after hours of waiting for the morning.
            let live = arrivals[index] ?? (services.indices.contains(index) && services[index]?.rests == true ? -4 : nil), closed = live.map { [-2, -3, -4].contains($0) } ?? false
            if closed, !overnight { unavailable = true }
            let arrival = overnight ? nil : live
            let buffer = boardingBuffers.indices.contains(index) ? max(0, boardingBuffers[index]) :
                ConnectionTiming.buffer(first: index == 0, walking: walks[index])
            func boarding(readyAt ready: Double) -> BoardingWait {
                BoardingTime.wait(official: arrival, readyAt: ready, buffer: buffer,
                    service: services.indices.contains(index) ? services[index] : nil,
                    secondsOfDay: timeOfDay,
                    boardingOffset: boardingOffsets.indices.contains(index) ? boardingOffsets[index] : 0,
                    minimumServiceWait: minimumServiceWaits.indices.contains(index) ? minimumServiceWaits[index] : 0,
                    departures: departures.indices.contains(index) ? departures[index] : [])
            }
            // When the rides before may run late, count on the bus that is caught even then. Only one particular bus
            // can be missed, though: a line that comes every few minutes is waited for just as long whenever the
            // rider gets there, and adding the whole delay too made every trip with a transfer look slower than it is.
            var ready = index > 0 && upper - lower > 120 ? upper : elapsed
            var result = boarding(readyAt: ready)
            var followed = false
            if ready > elapsed, (arrival ?? -1) < 0 {
                // By day a rare bus that the usual run catches is what the trip is for, not the one of tomorrow; the last
                // one at night is not to be counted on.
                let usual = boarding(readyAt: elapsed), delay = result.seconds + ready - usual.seconds - elapsed
                followed = result.evidence == .timetable && services.indices.contains(index) && services[index]?.followedSoon(secondsOfDay: timeOfDay + elapsed) == true
                if result.evidence != .timetable || followed || delay <= 900 || (delay >= rareBus && !Night.late(at: date.addingTimeInterval(elapsed))) { ready = elapsed; result = usual }
            }
            if index == 0 && result.missedNext { missed = true }
            if result.isEstimated { unknown += 1 }
            let before = elapsed, beforeLower = lower, beforeUpper = upper
            let wait = max(0, result.seconds + ready - before)
            let ride = max(0, riding[index])
            let rideSpread = ridingSpreads.indices.contains(index) ? max(0, ridingSpreads[index]) : 0
            // A reachable official departure is anchored to query time. Earlier
            // uncertainty changes how long we wait, not that departure's clock.
            if let departure = result.departureSeconds {
                elapsed = departure + ride
                lower = ready + result.lowerSeconds + ride; upper = ready + result.upperSeconds + ride
                // Catching that departure absorbs how early or late the earlier rides ran.
                spread = rideSpread
            } else if followed {
                // Early or late, the rider is on the train met then: the trains themselves run to the minute.
                spread += rideSpread
                elapsed = ready + result.seconds + ride
                lower = beforeLower + boarding(readyAt: beforeLower).seconds + ride
                upper = beforeUpper + boarding(readyAt: beforeUpper).seconds + 60 + ride
            } else if result.evidence == .timetable || result.missedNext {
                spread += rideSpread
                elapsed = ready + result.seconds + ride
                lower = ready + result.lowerSeconds + ride
                upper = max(ready, beforeUpper) + result.upperSeconds + ride
            } else {
                spread += rideSpread
                elapsed = ready + result.seconds + ride
                lower = beforeLower + result.lowerSeconds + ride
                upper = max(ready, beforeUpper) + result.upperSeconds + ride
            }
            waits.append(BoardingWait(seconds: wait,
                lowerSeconds: max(0, lower - ride - beforeUpper),
                upperSeconds: max(0, upper - ride - beforeLower),
                evidence: result.evidence, missedNext: result.missedNext, departureSeconds: result.departureSeconds, untilOpening: result.untilOpening))
            waiting += wait
            if wait >= longWait { overnight = true }
        }
        elapsed += walks.last ?? 0
        lower += walks.last ?? 0; upper += walks.last ?? 0
        let walkingSeconds = walks.reduce(0, +)
        let cycled = cyclingSeconds.isFinite ? min(walkingSeconds, max(0, cyclingSeconds)) : 0
        // Preferring short waits is about waits at the stop, not the night at home before the first metro.
        let atHome = waits.first.map { trains.contains { $0 != nil } || $0.evidence == .unknown || $0.seconds < homeWait($0) ? 0 : $0.seconds - firstRideMargin } ?? 0
        let score = JourneyPreferenceCost.score(elapsed: elapsed, walking: walkingSeconds - cycled, waiting: waiting - atHome,
            transfers: max(0, riding.count - 1), rentals: rentalCount,
            unknownWaits: waits.filter { $0.evidence == .unknown }.count, supplyRisk: supplyRisk, preferences: preferences)
        var result = TripAssessment(score: unavailable ? .infinity : score, elapsedSeconds: elapsed,
            walkingSeconds: walkingSeconds, waitingSeconds: waiting, missedFirstArrival: missed,
            uncertainWaits: unknown, unavailable: unavailable, waits: waits,
            lowerSeconds: min(lower, elapsed), upperSeconds: max(upper, elapsed),
            earliestSeconds: max(0, min(lower, elapsed) - spread), latestSeconds: max(upper, elapsed) + spread, referenceDate: date)
        result.trainIndex = trains.firstIndex { $0 != nil }
        return result
    }

    /// A wait this long is not part of riding a city bus or metro: service has not begun yet.
    public static let longWait = 3_600.0
    /// A bus this long behind another is a rare one. Most of those come every hour: a limit of an hour itself would
    /// let a few seconds decide.
    static let rareBus = 3_000.0
    /// From how long on the first ride is waited for at home: half an hour when service has not begun yet.
    static func homeWait(_ wait: BoardingWait) -> Double { wait.untilOpening ? shortestHold : longWait }
    /// How early to be at the first bus or metro of the morning.
    public static let firstRideMargin = 300.0
    struct Night {
        let total: Double, stranded: Double
        /// Hours at home until the first bus or metro of the morning; zero for a trip that starts now, or by train.
        let idle: Double
        let known: Bool, rides: Bool
        /// That is the wait for the first service of the day, not for a rare bus.
        let opening: Bool
        /// Asked in the hours when buses do not run as a matter of course.
        let late: Bool
        static func late(at date: Date) -> Bool { TripRanking.lateNight(at: date) }
        static func evening(at date: Date) -> Bool { TripRanking.evening(at: date) }
    }
    /// From when on a trip may be one for the morning: in the small towns the last bus has gone by then.
    public static func evening(at date: Date) -> Bool {
        let hour = BusServiceWindow.secondsOfDay(at: date) / 3_600
        return hour >= 18 || hour < 5.5
    }
    /// The hours when buses do not run as a matter of course.
    public static func lateNight(at date: Date) -> Bool {
        let hour = BusServiceWindow.secondsOfDay(at: date) / 3_600
        return hour >= 22.5 || hour < 5.5
    }
    /// Trips that strand the rider for hours, where another gets there no later than that wait is long, and trips
    /// of tomorrow morning where another has arrived before they even begin. Nor does anyone go out at night for a bus
    /// whose hours nobody knows, when the first trips of the morning are known. By day such a bus does run: it is taken
    /// today rather than one with known hours tomorrow.
    static func strands(_ trip: Night, among others: [Night]) -> Bool {
        let night = 28_800.0
        return (trip.stranded > 0 && others.contains { $0.stranded == 0 && ($0.known || !trip.late || trip.total > night) && $0.total <= trip.total + trip.stranded }) ||
            (trip.idle > 0 && others.contains { $0.stranded == 0 && ($0.known || !trip.late || trip.idle > night) && $0.rides && $0.total <= trip.idle }) ||
            (trip.late && !trip.known && trip.rides && others.contains { $0.idle > 0 && $0.idle <= night && $0.opening && $0.known && $0.stranded == 0 })
    }
    /// The trips to leave out for that reason, by id.
    public static func stranding(_ trips: [(id: String, timing: JourneyDuration)]) -> [String] {
        let nights = trips.map { Night(total: $0.timing.totalSeconds, stranded: $0.timing.strandedSeconds, idle: $0.timing.morningSeconds,
                                       known: $0.timing.unknownWaits == 0, rides: !$0.timing.waits.isEmpty, opening: $0.timing.waits.first?.untilOpening == true, late: Night.late(at: $0.timing.referenceDate)) }
        return zip(trips, nights).filter { strands($0.1, among: nights) }.map(\.0.id)
    }
    /// From here on a rider waits at home, not at the station.
    public static let shortestHold = 1_800.0
    /// How long the rider can stay before setting out for the trip's train, with ten minutes for each earlier wait
    /// and ten on the platform. Zero without a train, and when it is time to go anyway.
    public static func heldSeconds(_ trip: TransitTrip, at date: Date, walkingDurations: [Double?] = [], ridingDurations: [Double]? = nil) -> Double {
        guard let index = trip.trainIndexes.first, let train = trip.rides[index].train else { return 0 }
        let walking = trip.planningWalkSeconds.prefix(index + 1).enumerated().reduce(0.0) { sum, item in
            sum + max(0, (walkingDurations.indices.contains(item.offset) ? walkingDurations[item.offset] : nil) ?? item.element)
        }
        let riding = (ridingDurations ?? trip.rideSeconds).prefix(index).reduce(0) { $0 + max(0, $1) }
        let held = train.departure.timeIntervalSince(date) - walking - riding - Double(index + 1) * 600
        return held >= shortestHold ? (held / 60).rounded(.down) * 60 : 0
    }

    /// A trip whose train leaves much later is timed from when the rider sets out for it: the first metro of the
    /// morning, not the last bus of the evening. `departures` are counted from then too (see `heldSeconds`).
    public static func assessment(_ trip: TransitTrip, estimates: EstimateFeed, at date: Date,
                                  preferences: LiveSettings.Planning = .init(),
                                  walkingDurations: [Double?]? = nil, ridingDurations: [Double]? = nil,
                                  ridingSpreads: [Double]? = nil, cyclingSeconds: Double? = nil,
                                  rentalCount: Int? = nil, supplyRisk: Double? = nil,
                                  departures: [[BoardingDeparture]] = []) -> TripAssessment {
        func assessed(_ start: Date, _ estimates: EstimateFeed, _ departures: [[BoardingDeparture]]) -> TripAssessment {
            assessedNow(trip, estimates: estimates, at: start, preferences: preferences, walkingDurations: walkingDurations, ridingDurations: ridingDurations,
                        ridingSpreads: ridingSpreads, cyclingSeconds: cyclingSeconds, rentalCount: rentalCount, supplyRisk: supplyRisk, departures: departures)
        }
        let held = heldSeconds(trip, at: date, walkingDurations: walkingDurations ?? [], ridingDurations: ridingDurations)
        guard held > 0 else {
            let value = assessed(date, estimates, departures)
            if value.unavailable, trip.forTheMorning, let morning = inTheMorning(from: date, { assessed($0, .init(), []) }) {
                return settingOutLater(morning, over: shortestHold, from: date) { assessed($0, .init(), []) }
            }
            return trip.rides.contains { $0.train != nil } ? value : settingOutLater(value, from: date) { assessed($0, .init(), []) }
        }
        var seconds = held
        while seconds > 0 {
            let value = assessed(date.addingTimeInterval(seconds), .init(), seconds == held ? departures : [])
            if !value.unavailable { return value.held(seconds, from: date) }
            // Waits longer than allowed for: the rider sets out that much earlier.
            seconds -= 900
            if held - seconds > 7_200 { break }
        }
        return assessed(date, .init(), [])
    }
    /// How near a trip's first bus is to leaving without the rider, and what that would cost.
    public struct Haste: Sendable, Equatable {
        /// The time someone takes from seeing a route until they are on their way: read it, get up, out of the door.
        public static let settingOut = 120.0
        /// How much of that time the bus no longer leaves them, from none to all of it. At a change: how likely it fails.
        public let chance: Double
        /// How much later the trip arrives on the bus after it.
        public let cost: Double
        public init(chance: Double, cost: Double) { self.chance = min(1, max(0, chance)); self.cost = max(0, cost) }
        public var seconds: Double { chance * cost }
        /// Worth telling the rider: a metro that comes every few minutes is not.
        public var presses: Bool { seconds >= 120 && cost >= 600 }
    }
    /// A bus one second too early and a trip is twenty minutes longer: the best way changed three times in a minute, each
    /// time to a bus that was about to go. Counted in as it draws near, the trip gives way before its bus leaves and not
    /// when it has left. Nil where there is time enough, where nobody
    /// knows when the bus comes, at the stop itself, and for a booked train.
    public static func haste(_ trip: TransitTrip, assessed value: TripAssessment, estimates: EstimateFeed, at date: Date,
                             preferences: LiveSettings.Planning = .init(), walkingDurations: [Double?]? = nil, ridingDurations: [Double]? = nil,
                             ridingSpreads: [Double]? = nil, departures: [[BoardingDeparture]] = []) -> Haste? {
        var walking: [Double?] = walkingDurations ?? trip.planningWalkSeconds
        guard value.heldSeconds == 0, !value.unavailable, let ride = trip.rides.first, ride.train == nil,
              let first = value.waits.first, [.official, .gps, .timetable].contains(first.evidence), !first.untilOpening, let planned = trip.planningWalkSeconds.first, !walking.isEmpty else { return nil }
        // A bus known by its position alone is not counted on to the second.
        let early = first.evidence == .gps ? max(0, first.seconds - first.lowerSeconds) : 0
        let walk = walking[0] ?? planned, slack = first.seconds - early - ConnectionTiming.buffer(first: true, walking: walk)
        guard walk >= 30, slack < Haste.settingOut else { return nil }
        walking[0] = walk + max(0, slack) + 1
        let next = assessedNow(trip, estimates: estimates, at: date, preferences: preferences, walkingDurations: walking, ridingDurations: ridingDurations,
                               ridingSpreads: ridingSpreads, cyclingSeconds: nil, rentalCount: nil, supplyRisk: nil, departures: departures)
        let cost = next.unavailable ? longWait : min(longWait, next.elapsedSeconds - value.elapsedSeconds)
        return cost > 0 ? Haste(chance: 1 - slack / Haste.settingOut, cost: cost) : nil
    }
    /// How likely each change of buses fails, and what that would cost: one entry for every wait, nil where it hardly
    /// matters. The trip counts on a bus it reaches by two minutes; when the next one is forty minutes behind, the rider
    /// should know, and a trip without that gamble is worth a few minutes more.
    /// `again` is the same trip with other walks; `relief` how long another bus to the same stop is in coming, for the
    /// ride with this number and a moment in seconds.
    static func changes(_ value: TripAssessment, riding: [Double], walking: [Double], spreads: [Double], buffers: [Double], booked: [Bool],
                        relief: ((Int, Double) -> Double?)?, again: ([Double]) -> TripAssessment) -> [Haste?] {
        value.waits.indices.map { index in
            let wait = value.waits[index]
            guard index > 0, !value.unavailable, riding.indices.contains(index), walking.indices.contains(index), booked.indices.contains(index), !booked[index],
                  [.official, .gps, .timetable].contains(wait.evidence), !wait.untilOpening else { return nil }
            // The times of arrival are a minute or two out themselves, then comes what the ride before may take longer.
            let before = value.waits[index - 1], ride = spreads.indices.contains(index - 1) ? spreads[index - 1] / 1.5 : 0
            let waited = max(0, before.upperSeconds - before.lowerSeconds) / 4
            let spread = (90 * 90 + ride * ride + waited * waited).squareRoot()
            let chance = 0.5 * erfc(wait.seconds / (spread * 2.0.squareRoot()))
            guard chance >= 0.03 else { return nil }
            var late = walking; late[index] += max(0, wait.seconds - (buffers.indices.contains(index) ? buffers[index] : 0)) + 1
            let next = again(late)
            var lost = Haste(chance: chance, cost: next.unavailable ? longWait : min(longWait, next.elapsedSeconds - value.elapsedSeconds + value.heldSeconds))
            if let relief, lost.seconds >= 60 {
                let leaves = value.heldSeconds + walking[...index].reduce(0, +) + (0..<index).reduce(0) { $0 + value.waits[$1].seconds + riding[$1] } + wait.seconds
                if let other = relief(index, leaves) { lost = Haste(chance: chance, cost: min(lost.cost, other)) }
            }
            return lost.cost > 0 ? lost : nil
        }
    }
    public static func changes(_ trip: TransitTrip, assessed value: TripAssessment, estimates: EstimateFeed, at date: Date,
                               preferences: LiveSettings.Planning = .init(), walkingDurations: [Double?]? = nil, ridingDurations: [Double]? = nil,
                               ridingSpreads: [Double]? = nil, departures: [[BoardingDeparture]] = [],
                               relief: ((Int, Double) -> Double?)? = nil) -> [Haste?] {
        guard trip.rides.count > 1 else { return [] }
        // A trip that sets out later is timed on timetables alone.
        let start = date.addingTimeInterval(value.heldSeconds), live = value.heldSeconds == 0
        let walking = walks(of: trip, walkingDurations), spreads = spreads(of: trip, riding: ridingDurations, ridingSpreads)
        return changes(value, riding: ridingDurations ?? trip.rideSeconds, walking: walking, spreads: spreads, buffers: ConnectionTiming.buffers(for: trip, walking: walking, ridingSpreads: spreads),
                       booked: trip.rides.map { $0.train != nil }, relief: relief) { late in
            assessedNow(trip, estimates: live ? estimates : .init(), at: start, preferences: preferences, walkingDurations: late, ridingDurations: ridingDurations,
                        ridingSpreads: spreads, cyclingSeconds: nil, rentalCount: nil, supplyRisk: nil, departures: live ? departures : [])
        }
    }
    private static func walks(of trip: TransitTrip, _ durations: [Double?]?) -> [Double] {
        trip.planningWalkSeconds.enumerated().map { index, seconds -> Double in
            if let durations, durations.indices.contains(index), let seconds = durations[index] { return seconds }
            return seconds
        }
    }
    private static func spreads(of trip: TransitTrip, riding: [Double]?, _ known: [Double]?) -> [Double] {
        known ?? zip(trip.rides, riding ?? trip.rideSeconds).map { ride, seconds in
            seconds * (ride.train != nil ? RidingTimeEstimate.Evidence.railTimetable : ride.route.mode == .bus ? .officialProfile : .railProfile).spreadFraction
        }
    }
    /// A city trip that would wait hours at a transfer: set out later, if that arrives as early. The first bus of five o'clock
    /// at a metro that opens at six is such a trip too; `value` itself may set out later than `date` already.
    private static func settingOutLater(_ value: TripAssessment, over limit: Double = longWait, from date: Date, _ assessed: (Date) -> TripAssessment) -> TripAssessment {
        guard !value.unavailable, let wait = value.waits.dropFirst().filter({ $0.evidence != .unknown }).map(\.seconds).max(), wait >= limit else { return value }
        // After a night at a station, a quarter of that time is well worth arriving later by.
        // Nobody spends it there at all: any bus of the morning is better.
        let later = wait >= 18_000 ? wait / 2 : max(300, min(2_700, wait / 4))
        for margin in [600.0, 1_500, 2_700] {
            let seconds = value.heldSeconds + ((wait - margin) / 60).rounded(.down) * 60, trip = assessed(date.addingTimeInterval(seconds))
            guard !trip.unavailable, trip.unknownWaits <= value.unknownWaits, trip.strandedSeconds == 0, seconds + trip.elapsedSeconds <= value.elapsedSeconds + later else { continue }
            // The wait for the first bus is spent at home too, when that is the same bus and the same arrival.
            if let first = trip.waits.first, first.evidence == .timetable, first.seconds > 1_200 {
                let more = ((first.seconds - 600) / 60).rounded(.down) * 60, closer = assessed(date.addingTimeInterval(seconds + more))
                if !closer.unavailable, closer.unknownWaits <= trip.unknownWaits, closer.strandedSeconds == 0, more + closer.elapsedSeconds <= trip.elapsedSeconds + 60 {
                    return closer.held(seconds + more, from: date)
                }
            }
            return trip.held(seconds, from: date)
        }
        return value
    }
    /// A trip planned for the first bus of the morning, asked for at night: 「末班已過」 is about tonight. It is timed on the
    /// morning's timetable, from five minutes before that bus. Nil when nobody publishes when it comes.
    private static func inTheMorning(from date: Date, _ assessed: (Date) -> TripAssessment) -> TripAssessment? {
        let now = BusServiceWindow.secondsOfDay(at: date), day = 14_400.0
        guard Night.evening(at: date) else { return nil }
        let begins = now < day ? day - now : now < 43_200 ? 0 : 86_400 + day - now
        let first = assessed(date.addingTimeInterval(begins))
        guard !first.unavailable, let wait = first.waits.first, wait.evidence != .unknown else { return nil }
        for margin in [firstRideMargin, 600] {
            let seconds = begins + (max(0, wait.seconds - margin) / 60).rounded(.down) * 60
            guard seconds > 0 else { return first }
            let value = assessed(date.addingTimeInterval(seconds))
            if !value.unavailable, let wait = value.waits.first, wait.seconds < shortestHold { return value.held(seconds, from: date) }
        }
        return nil
    }
    private static func assessedNow(_ trip: TransitTrip, estimates: EstimateFeed, at date: Date, preferences: LiveSettings.Planning,
                                    walkingDurations: [Double?]?, ridingDurations: [Double]?, ridingSpreads: [Double]?, cyclingSeconds: Double?,
                                    rentalCount: Int?, supplyRisk: Double?, departures: [[BoardingDeparture]]) -> TripAssessment {
        let walking = walks(of: trip, walkingDurations), spreads = spreads(of: trip, riding: ridingDurations, ridingSpreads)
        return assess(riding: ridingDurations ?? trip.rideSeconds, walking: walking,
            arrivals: trip.rides.map { estimates.value(routeID: $0.route.parentID, stopID: $0.boarding.id, at: date) },
            preferences: preferences, minimumServiceWaits: trip.rides.map {
                $0.route.minimumServiceWait(direction: $0.direction, at: date, fullRouteSeconds: $0.fullRouteSeconds)
            }, services: trip.rides.map { $0.railService ?? $0.route.servicePlans[$0.direction]?.service(at: date) },
            boardingOffsets: trip.rides.map(\.boardingOffsetSeconds),
            ridingSpreads: spreads, at: date, cyclingSeconds: cyclingSeconds ?? trip.planningCyclingSeconds,
            rentalCount: rentalCount ?? trip.bikeConnections.count,
            boardingBuffers: ConnectionTiming.buffers(for: trip, walking: walking, ridingSpreads: spreads),
            supplyRisk: supplyRisk ?? trip.planningSupplyRisk, departures: departures, trains: trip.rides.map { $0.train?.departure })
    }

    /// Keep a reasonable direct alternative alongside meaningful time/walking trade-offs.
    public static func recommended(_ trips: [TransitTrip], estimates: EstimateFeed, at date: Date,
                                   preferences: LiveSettings.Planning = .init(), limit: Int = 3,
                                   walkingDurations: [String: [Double?]] = [:],
                                   ridingDurations: [String: [Double]] = [:], diverse: Bool = true,
                                   cyclingDurations: [String: Double] = [:], rentalCounts: [String: Int] = [:],
                                   choiceGroups: [String: String] = [:],
                                   departureOptions: [String: [[BoardingDeparture]]] = [:]) -> [TransitTrip] {
        guard limit > 0 else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: trips.map { ($0.id, $0) })
        let scores = Dictionary(uniqueKeysWithValues: trips.map { trip in
            (trip.id, assessment(trip, estimates: estimates, at: date, preferences: preferences,
                walkingDurations: walkingDurations[trip.id], ridingDurations: ridingDurations[trip.id],
                cyclingSeconds: cyclingDurations[trip.id],
                rentalCount: rentalCounts[trip.id] ?? (trip.bikeConnections.isEmpty ? ((cyclingDurations[trip.id] ?? 0) > 0 ? 1 : 0) : trip.bikeConnections.count),
                departures: departureOptions[trip.id] ?? []))
        })
        // Connector durations include cycling so departure feasibility and arrival clocks
        // remain correct. Only the preference cost and walking comparison exclude riding.
        func cycling(_ id: String) -> Double {
            let seconds = cyclingDurations[id] ?? byID[id]?.planningCyclingSeconds ?? 0
            return seconds.isFinite ? min(scores[id]!.walkingSeconds, max(0, seconds)) : 0
        }
        func walking(_ id: String) -> Double { scores[id]!.walkingSeconds - cycling(id) }
        let usable = trips.filter { scores[$0.id]?.unavailable == false }
        let totals = usable.map { trip in
            let value = scores[trip.id]!
            return Night(total: value.elapsedSeconds, stranded: value.strandedSeconds, idle: value.morningSeconds,
                         known: value.unknownWaits == 0, rides: !value.waits.isEmpty, opening: value.waits.first?.untilOpening == true, late: Night.late(at: date))
        }
        let ordered = usable.enumerated().filter { !strands(totals[$0.offset], among: totals) }.map(\.element).sorted {
            let a = scores[$0.id]!.score, b = scores[$1.id]!.score
            if a != b { return a < b }
            if $0.transfers != $1.transfers { return $0.transfers < $1.transfers }
            return $0.id < $1.id
        }
        guard diverse, !ordered.isEmpty else { return Array(ordered.prefix(limit)) }
        func rentals(_ id: String) -> Int {
            if let count = rentalCounts[id] { return max(0, count) }
            if let count = byID[id]?.bikeConnections.count, count > 0 { return count }
            return cycling(id) > 0 ? 1 : 0
        }
        func group(_ trip: TransitTrip) -> String { choiceGroups[trip.id] ?? trip.familyID }
        // Keep useful trade-offs, then collapse the same bus chain only after walking is verified.
        let frontier = ordered.filter { candidate in
            let a = scores[candidate.id]!
            return !ordered.contains { other in
                guard other.id != candidate.id else { return false }
                // Requiring a bike (or two rentals) is a real tradeoff, even if it saves time.
                guard rentals(other.id) <= rentals(candidate.id) else { return false }
                // 高鐵 is faster and 台鐵 cheaper; neither replaces the other.
                guard other.trainFamily == candidate.trainFamily || candidate.trainFamily == nil else { return false }
                let b = scores[other.id]!
                let fewerTransfers = other.transfers < candidate.transfers
                return b.elapsedSeconds <= a.elapsedSeconds + (fewerTransfers ? 60 : 0) &&
                    walking(other.id) <= walking(candidate.id) + (fewerTransfers ? 30 : 0) &&
                    other.transfers <= candidate.transfers && b.unknownWaits <= a.unknownWaits &&
                    (b.elapsedSeconds < a.elapsedSeconds - 30 || walking(other.id) < walking(candidate.id) - 30 || other.transfers < candidate.transfers || rentals(other.id) < rentals(candidate.id))
            }
        }
        let best = frontier.first ?? ordered[0]
        let fastest = (frontier.isEmpty ? ordered : frontier).min { scores[$0.id]!.elapsedSeconds < scores[$1.id]!.elapsedSeconds }!
        var result = [best]
        func append(_ candidate: TransitTrip?) {
            guard let candidate, result.count < limit else { return }
            let duplicate = result.contains { other in
                if other.id == candidate.id { return true }
                guard group(other) == group(candidate) else { return false }
                // Native verified choices may board the same line at meaningfully different
                // stops. Merge only near-equivalent elapsed/walking times in that case.
                guard !choiceGroups.isEmpty else { return true }
                return abs(scores[other.id]!.elapsedSeconds - scores[candidate.id]!.elapsedSeconds) <= 60 &&
                    abs(walking(other.id) - walking(candidate.id)) <= 120
            }
            guard !duplicate else { return }
            result.append(candidate)
        }
        if scores[fastest.id]!.elapsedSeconds < scores[best.id]!.elapsedSeconds - 60 { append(fastest) }
        let reasonable = frontier.filter { scores[$0.id]!.elapsedSeconds <= scores[fastest.id]!.elapsedSeconds + 900 }
        append(reasonable.min { walking($0.id) < walking($1.id) })
        append(reasonable.first { $0.transfers == 0 })
        append(reasonable.min { rentals($0.id) < rentals($1.id) })
        for trip in reasonable { append(trip) }
        return result
    }
}

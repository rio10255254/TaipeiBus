import Foundation

/// Elapsed travel time is independent of preference penalties used to order alternatives.
public struct JourneyDuration: Equatable, Sendable {
    public let walkingSeconds: Double
    public let waitingSeconds: Double
    /// Time at home before setting out for a train that leaves much later: in the total, in no wait.
    public let heldSeconds: Double
    /// The ride waited for at home: the first timetabled train, or a first bus or metro over an hour away.
    private let anchorIndex: Int?
    /// Hours at a stop on the way, see `TripAssessment`.
    public let strandedSeconds: Double
    /// Hours at home until the first bus or metro of the morning, see `TripAssessment`.
    public let morningSeconds: Double
    /// Those hours are a night: what runs next is the morning's. A village bus an hour and a half away by day is not.
    /// The day turns at half past four, when nothing runs.
    public var overnight: Bool {
        func day(_ date: Date) -> Int { TaipeiClock.dayNumber(date.addingTimeInterval(-16_200)) }
        return morningSeconds > 0 && day(referenceDate) != day(referenceDate.addingTimeInterval(morningSeconds))
    }
    /// How long the rider may still stay before setting out, two minutes early for a train and five for the first bus
    /// or metro. Zero when it is time to go, and once the trip is under way.
    public private(set) var idleSeconds: Double
    public let ridingSeconds: Double
    public let uncertainWaits: Int
    public let waits: [BoardingWait]
    public let referenceDate: Date
    public let lowerTotalSeconds: Double
    public let upperTotalSeconds: Double
    /// Arrival bounds that also include ride-time variability; used only for arrival clocks.
    public let earliestTotalSeconds: Double
    public let latestTotalSeconds: Double
    /// Position is estimated, but a known ride duration may still support an
    /// approximate arrival clock. Unknown departures remain a separate guard.
    public var positionUncertain = false
    /// Part of `walkingSeconds` that is spent riding a YouBike, including unlocking and docking.
    public var cyclingSeconds: Double = 0
    public var cyclingHandlingSeconds: Double = 0
    /// Already included in walkingSeconds; never added to the journey a second time.
    public var stationSeconds: Double = 0
    /// Weighed when routes are compared, and no part of any time here.
    public var haste: TripRanking.Haste? = nil
    /// How likely each change of buses fails, and what it costs then: as `waits`, or empty.
    public var changes: [TripRanking.Haste?] = []
    /// The worst of them.
    public var change: TripRanking.Haste? { changes.compactMap { $0 }.max { $0.seconds < $1.seconds } }
    /// What to know about changing to the ride at this place in `waits`: that the bus on the sign leaves too early, or that
    /// it is a near thing, and what that costs.
    public func changeNote(_ place: Int) -> String? {
        guard place > 0, waits.indices.contains(place) else { return nil }
        if waits[place].missedNext { return AppText.text("前一班可能趕不上，已算搭下一班。") }
        guard changes.indices.contains(place), let change = changes[place], change.presses else { return nil }
        return AppText.text("轉車很趕，沒趕上要多等約 %@ 分。", Int((change.cost / 60).rounded()))
    }
    /// Under way: when each ride still ahead is boarded and left. Before setting out the planner works this out.
    public private(set) var ahead: [RideTime]? = nil
    /// Part of `walkingSeconds` that is driven in a car or taxi, with the wait for the taxi beside it.
    public var drivingSeconds: Double = 0
    public var hailingSeconds: Double = 0
    /// Really on foot, station halls included.
    public var onFootSeconds: Double { max(0, walkingSeconds - cyclingSeconds - drivingSeconds - hailingSeconds) }
    public var ridingEvidence: RidingTimeEstimate.Evidence = .typical
    public struct Component: Equatable, Sendable, Identifiable {
        public enum Kind: String, Sendable { case walking, station, waiting, transit, cycling, handling, hailing, driving }
        public let kind: Kind
        public let seconds: Double
        public var unconfirmed = false
        public var id: Kind { kind }
        public var title: String {
            switch kind {
            case .walking: return AppText.text("步行")
            case .station: return AppText.text("進出站與轉乘")
            case .waiting: return AppText.text("候車")
            case .transit: return AppText.text("搭車")
            case .cycling: return AppText.text("騎車")
            case .handling: return AppText.text("取還車")
            case .hailing: return AppText.text("等計程車")
            case .driving: return AppText.text("計程車")
            }
        }
        public var durationLabel: String {
            unconfirmed ? AppText.text("候車待確認") : AppText.about(max(1, Int(ceil(seconds / 60))))
        }
    }
    /// A partition of the elapsed time, including bike handling and indoor access exactly once.
    public var components: [Component] {
        let cycling = min(walkingSeconds, max(0, cyclingSeconds))
        let handling = min(cycling, max(0, cyclingHandlingSeconds))
        let driving = min(max(0, walkingSeconds - cycling), max(0, drivingSeconds))
        let hailing = min(max(0, walkingSeconds - cycling - driving), max(0, hailingSeconds))
        let station = min(max(0, walkingSeconds - cycling - driving - hailing), max(0, stationSeconds))
        return [Component(kind: .hailing, seconds: hailing), Component(kind: .driving, seconds: driving),
                Component(kind: .walking, seconds: max(0, walkingSeconds - cycling - driving - hailing - station)),
                Component(kind: .station, seconds: station), Component(kind: .waiting, seconds: max(0, heldSeconds + waitingSeconds - idleSeconds), unconfirmed: unknownWaits > 0),
                Component(kind: .transit, seconds: ridingSeconds), Component(kind: .cycling, seconds: cycling - handling),
                Component(kind: .handling, seconds: handling)].filter { $0.seconds > 0 }
    }
    public func timeZoneNote(in timeZone: TimeZone = .current) -> String? {
        guard let taipei = TimeZone(identifier: "Asia/Taipei"),
              timeZone.secondsFromGMT(for: referenceDate) != taipei.secondsFromGMT(for: referenceDate) else { return nil }
        return AppText.text("台北時間")
    }
    /// All preview surfaces share the same departure instant rather than creating their own clocks.
    public static func previewDate(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / 15) * 15)
    }
    /// The latest moment to set out and still catch the first train, two minutes early on the platform.
    /// Nil when a city trip simply starts now.
    public func leaveBy(_ rides: [TransitRide]) -> Date? {
        guard let index = rides.firstIndex(where: { $0.train != nil }) ?? anchorIndex, waits.indices.contains(index), rides.indices.contains(index) else { return nil }
        return referenceDate.addingTimeInterval(heldSeconds + max(0, waits[index].seconds - (rides[index].train != nil ? 120 : TripRanking.firstRideMargin)))
    }
    /// The wait for this ride is spent at home, all but the last minutes: nobody stands at the stop for it.
    public func waitsAtHome(_ index: Int) -> Bool { index == anchorIndex && idleSeconds >= 60 }
    /// Minutes in hand on the platform before the first train. Nil without one.
    public func spareMinutes(_ rides: [TransitRide]) -> Int? {
        guard let index = rides.firstIndex(where: { $0.train != nil }), waits.indices.contains(index) else { return nil }
        return Int((heldSeconds + waits[index].seconds) / 60)
    }
    /// A wait before the train does not move the train: only the ones after it leave the arrival open.
    public var unknownWaits: Int { waits.dropFirst(anchorIndex ?? 0).filter { $0.evidence == .unknown }.count }
    public var travelSeconds: Double { walkingSeconds + ridingSeconds }
    /// A bus counted on earlier has gone since: its wait is open now, or the trip takes minutes longer than it did.
    public func hasSlipped(since earlier: JourneyDuration, by seconds: Double = 300) -> Bool {
        unknownWaits > earlier.unknownWaits || totalSeconds > earlier.totalSeconds + seconds
    }
    /// Waiting at stops and platforms, without the time at home.
    public var waitingOnTheWay: Double { max(0, heldSeconds + waitingSeconds - idleSeconds) }
    /// From `referenceDate` until arriving; what trips are compared by.
    public var totalSeconds: Double { heldSeconds + walkingSeconds + waitingSeconds + ridingSeconds }
    /// From setting out until arriving: what a rider calls the length of the trip. A train tomorrow morning does not
    /// make it ten hours long.
    public var tripSeconds: Double { max(0, totalSeconds - idleSeconds) }
    /// The minute of arriving, as a rider works it out from what stands beside it: 「12:00 出發、約 43 分鐘」 is 12:43,
    /// where cutting the seconds off the exact moment said 12:42.
    public var arrival: Date { arrival(after: totalSeconds) }
    private func arrival(after seconds: Double) -> Date {
        let leaving = floor((referenceDate.timeIntervalSince1970 + idleSeconds) / 60) * 60
        return Date(timeIntervalSince1970: leaving + Double(minutes(seconds - idleSeconds)) * 60)
    }
    public var label: String {
        summaryLabel()
    }
    public func summaryLabel(remaining: Bool = false) -> String {
        // Standing at the destination read as 剩餘約 0 分.
        if remaining, unknownWaits == 0, totalSeconds <= 0 { return AppText.text("即將抵達") }
        let key = unknownWaits > 0 ? (remaining ? "剩餘行程約 %@ 分" : "行程約 %@ 分") : (remaining ? "剩餘約 %@ 分" : "全程約 %@ 分")
        let count = minutes(unknownWaits > 0 ? travelSeconds : remaining ? totalSeconds : tripSeconds)
        guard count >= 60 else { return AppText.text(key, count) }
        return AppText.text(key.replacingOccurrences(of: "%@ 分", with: "%@ 小時 %@ 分"), count / 60, count % 60)
    }
    public var comparisonLabel: String { unknownWaits > 0 ? AppText.text("全程待確認") : label }
    public var conciseLabel: String {
        unknownWaits > 0 ? AppText.text("時間待確認") : AppText.about(minutes(tripSeconds))
    }
    public var arrivalClockLabel: String {
        if unknownWaits > 0 { return AppText.text("抵達待確認") }
        if latestTotalSeconds - earliestTotalSeconds >= 120 {
            return clock(referenceDate.addingTimeInterval(earliestTotalSeconds)) + "–" + clock(arrival(after: latestTotalSeconds))
        }
        return clock(arrival)
    }
    public var ridingSourceLabel: String {
        RidingTimeEstimate(seconds: ridingSeconds, evidence: ridingEvidence, observedVehicles: 0).sourceLabel
    }
    public var breakdownLabel: String {
        if cyclingSeconds > 0 {
            let onFoot = max(0, walkingSeconds - cyclingSeconds)
            let riding = max(0, cyclingSeconds - cyclingHandlingSeconds)
            let breakdown = ridingSeconds <= 0
                ? AppText.text("步行 %@ 分 · 騎車 %@ 分", minutes(onFoot), minutes(riding))
                : AppText.text("步行 %@ 分 · 騎車 %@ 分 · 搭車 %@ 分", minutes(onFoot), minutes(riding), minutes(ridingSeconds))
            return cyclingHandlingSeconds > 0 ? breakdown + AppText.text(" · 取還車 %@ 分", minutes(cyclingHandlingSeconds)) : breakdown
        }
        if drivingSeconds > 0 {
            return AppText.text("計程車 %@ 分 · 步行 %@ 分 · 搭車 %@ 分", minutes(drivingSeconds + hailingSeconds), minutes(onFootSeconds), minutes(ridingSeconds))
        }
        return AppText.text("步行 %@ 分 · 搭車 %@ 分", minutes(walkingSeconds), minutes(ridingSeconds))
    }
    public var waitingLabel: String {
        if waits.isEmpty, drivingSeconds > 0 { return AppText.text("已含等計程車約 %@ 分", minutes(hailingSeconds)) }
        if waits.isEmpty { return cyclingSeconds > 0 ? AppText.text("騎車即可") : AppText.text("步行即可") }
        if unknownWaits > 0 { return AppText.text(waits.dropFirst().contains(where: { $0.evidence == .unknown }) ? "轉乘候車待確認" : "候車待確認") }
        // Transfer waits can be correlated: arriving earlier means waiting longer
        // for the same reachable departure. Use the whole-journey bounds.
        let lower = max(0, lowerTotalSeconds - travelSeconds - idleSeconds), upper = max(lower, upperTotalSeconds - travelSeconds - idleSeconds)
        if upper < 30 { return AppText.text("即將可搭") }
        return minutes(upper) - minutes(lower) >= 2 ? AppText.text("候車約 %@–%@ 分", minutes(lower), minutes(upper)) : AppText.minutes(minutes(heldSeconds + waitingSeconds - idleSeconds), in: "候車約 %@ 分")
    }
    /// The headline is door-to-door; this subtitle makes clear that waiting is already included.
    public var includedWaitingLabel: String {
        guard !waits.isEmpty, unknownWaits == 0 else { return waitingLabel }
        let lower = max(0, lowerTotalSeconds - travelSeconds - idleSeconds), upper = max(lower, upperTotalSeconds - travelSeconds - idleSeconds)
        if upper < 30 { return AppText.text("已含候車 · 即將可搭") }
        return minutes(upper) - minutes(lower) >= 2
            ? AppText.text("含候車約 %@–%@ 分", minutes(lower), minutes(upper))
            : AppText.text("含候車約 %@ 分", minutes(heldSeconds + waitingSeconds - idleSeconds))
    }
    public var missedNext: Bool { waits.first?.missedNext == true }
    public var arrivalLabel: String {
        if unknownWaits > 0 { return AppText.text("抵達待確認") }
        if latestTotalSeconds - earliestTotalSeconds >= 120 {
            return joined(AppText.text("約 %@–%@ 抵達", clock(referenceDate.addingTimeInterval(earliestTotalSeconds)), clock(arrival(after: latestTotalSeconds))))
        }
        return joined(AppText.text("約 %@ 抵達", clock(arrival)))
    }
    /// The central estimate is the first thing to read; detailed bounds remain
    /// available in the journey's timing explanation.
    public var expectedArrivalLabel: String {
        if unknownWaits > 0 { return arrivalLabel }
        return joined(AppText.text("約 %@ 抵達", clock(arrival)))
    }
    public var expectedWaitingLabel: String {
        guard !waits.isEmpty, unknownWaits == 0 else { return waitingLabel }
        let waiting = max(0, heldSeconds + waitingSeconds - idleSeconds)
        return waiting < 30 ? AppText.text("已含候車 · 即將可搭") : AppText.minutes(minutes(waiting), in: "含候車約 %@ 分")
    }
    /// When each ride leaves its boarding stop and reaches the stop to get off at, in seconds from
    /// `referenceDate`. Nil while any wait is unknown: a step never promises a clock the total cannot.
    public func rideTimes(walking: [Double], riding: [Double]) -> [RideTime]? {
        guard unknownWaits == 0, !riding.isEmpty, waits.count == riding.count, walking.count >= riding.count else { return nil }
        // Set out as late as the card says; the wait on the platform is what that leaves.
        var elapsed = idleSeconds
        return riding.indices.map { index in
            let board = elapsed + max(0, walking[index]) + max(0, waits[index].seconds - (index == anchorIndex ? idleSeconds - heldSeconds : 0))
            elapsed = board + max(0, riding[index])
            return RideTime(board: board, alight: elapsed)
        }
    }
    public struct RideTime: Equatable, Sendable {
        public let board: Double
        public let alight: Double
    }
    /// The Taipei clock time of `arrival`.
    public var arrivalClock: String { clock(arrival) }
    /// A Taipei clock time `seconds` after `referenceDate`.
    public func clockLabel(after seconds: Double) -> String { clock(referenceDate.addingTimeInterval(seconds)) }
    /// 「約明天 00:31 抵達」: no gap between two words.
    private func joined(_ text: String) -> String { text.replacingOccurrences(of: "約 明", with: "約明") }
    /// Started minutes count, but not a hair's breadth of one that adding up seconds leaves behind.
    private func minutes(_ seconds: Double) -> Int { max(seconds > 0 ? 1 : 0, Int(ceil(max(0, seconds) / 60 - 0.001))) }
    private func clock(_ date: Date) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "zh_TW"); formatter.timeZone = TimeZone(identifier: "Asia/Taipei")
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = formatter.timeZone!
        let same = calendar.isDate(date, inSameDayAs: referenceDate), tomorrow = !same && calendar.isDateInTomorrow(date)
        formatter.dateFormat = same || tomorrow ? "HH:mm" : "M/d HH:mm"
        return tomorrow ? AppText.text("明天 %@", formatter.string(from: date)) : formatter.string(from: date)
    }

    public init(riding: [Double], walking: [Double], arrivals: [Int?], minimumServiceWaits: [Double] = [],
                services: [BusDayService?] = [], boardingOffsets: [Double] = [], ridingSpreads: [Double] = [],
                at date: Date = Date(), boardingBuffers: [Double] = [], departures: [[BoardingDeparture]] = [], trains: [Date?] = [],
                relief: ((Int, Double) -> Double?)? = nil) {
        let assessment = TripRanking.assess(riding: riding, walking: walking, arrivals: arrivals,
            minimumServiceWaits: minimumServiceWaits, services: services, boardingOffsets: boardingOffsets,
            ridingSpreads: ridingSpreads, at: date, boardingBuffers: boardingBuffers, departures: departures, trains: trains)
        self.init(assessment: assessment, riding: riding)
        idleSeconds = 0
        ahead = rideTimes(walking: walking, riding: riding)
        changes = riding.count < 2 ? [] : TripRanking.changes(assessment, riding: riding, walking: walking, spreads: ridingSpreads, buffers: boardingBuffers,
            booked: riding.indices.map { trains.indices.contains($0) && trains[$0] != nil }, relief: relief) { late in
            TripRanking.assess(riding: riding, walking: late, arrivals: arrivals,
                minimumServiceWaits: minimumServiceWaits, services: services, boardingOffsets: boardingOffsets,
                ridingSpreads: ridingSpreads, at: date, boardingBuffers: boardingBuffers, departures: departures, trains: trains)
        }
    }
    public init(assessment: TripAssessment, riding: [Double]) {
        walkingSeconds = assessment.walkingSeconds
        waitingSeconds = assessment.waitingSeconds
        heldSeconds = assessment.heldSeconds; anchorIndex = assessment.anchorIndex; strandedSeconds = assessment.strandedSeconds; morningSeconds = assessment.morningSeconds
        idleSeconds = assessment.heldSeconds + max(0, assessment.waitingSeconds - assessment.waitingOnTheWay)
        ridingSeconds = riding.reduce(0) { $0 + max(0, $1) }
        uncertainWaits = assessment.uncertainWaits
        waits = assessment.waits; referenceDate = assessment.referenceDate
        lowerTotalSeconds = assessment.lowerSeconds; upperTotalSeconds = assessment.upperSeconds
        earliestTotalSeconds = assessment.earliestSeconds; latestTotalSeconds = assessment.latestSeconds
    }
}

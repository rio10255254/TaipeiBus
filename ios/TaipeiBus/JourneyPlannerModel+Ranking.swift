import SwiftUI
import MapKit
import TransitCore

// How long every way takes, which one comes first, and what each says about itself.
extension JourneyPlannerModel {
    /// A route found to be better than the one on the large card, with the one thing it gains.
    struct BetterRoute: Equatable { let id: String, gain: String }
    /// A finger already on its way down was aimed at the card that has just left.
    var justPromoted: Bool { Date().timeIntervalSince(lastPromotion) < 0.6 }
    /// True once for each route, so two close routes trading places do not keep tapping the rider.
    func shouldAlert(_ route: BetterRoute) -> Bool { alertedRoutes.insert(route.id).inserted }
    func finishPromotion(_ route: BetterRoute) { if promoted == route { promoted = nil } }
    /// Nil for a route that cannot be taken any more.
    private func standing(_ option: JourneyOption, at date: Date) -> JourneyDuration? {
        unavailableBoarding(option, at: date) == nil ? duration(option, at: date) : nil
    }
    /// Whether a listed route has lost the bus or train it was ranked by.
    func anySlipped(at date: Date) -> Bool {
        options.contains { option in
            guard let then = listedTimings[option.id] else { return false }
            return standing(option, at: date)?.hasSlipped(since: then) ?? true
        }
    }
    private func measured(_ option: JourneyOption, at date: Date) -> JourneyChoice? {
        guard let timing = duration(option, at: date) else { return nil }
        return JourneyChoice(id: option.id, group: option.taxiOnly ? "taxi" : "", elapsed: timing.totalSeconds,
            walking: timing.onFootSeconds, waiting: timing.waitingOnTheWay,
            transfers: max(0,option.rides.count-1), rentals: option.walks.filter { $0.bike != nil }.count,
            unknownWaits: timing.unknownWaits, fare: option.trainFare, expense: option.expense(at: clock(date)), hailed: option.hailed, idle: timing.idleSeconds,
            haste: hastes[option.id], change: timing.change)
    }
    private func noteBetterRoute(_ best: JourneyOption?, replaced: JourneyOption?, at date: Date) {
        func news(over current: JourneyOption) -> BetterRoute? {
            guard let best, best.id != current.id, let now = measured(current, at: date), let next = measured(best, at: date),
                  let gain = JourneyChoiceRanking.headline(for: next, versus: now) else { return nil }
            return BetterRoute(id: best.id, gain: gain)
        }
        if promoted != nil, promoted?.id != selectedID { promoted = nil }
        if !started, let replaced, replaced.id != selectedID, selectedID == best?.id {
            lastPromotion = Date()
            promoted = news(over: replaced)
#if DEBUG
            promotions.append(["from": replaced.id, "to": promoted?.id ?? "", "gain": promoted?.gain ?? ""])
#endif
        }
        // Passing a route over for one a minute slower is no answer once that one's bus has gone.
        if let best, best.id == seenRecommendation, let selected, let then = chosenTiming, let now = duration(selected, at: date), now.hasSlipped(since: then) {
            seenRecommendation = nil; alertedRoutes.remove(best.id)
        }
        var found: BetterRoute?
        if !started, comparisonChanged, !checkingWalks, best?.id != seenRecommendation, let selected { found = news(over: selected) }
        if better != found { better = found }
    }
    var freshAlternativeTransitSeconds: Double? {
        Date().timeIntervalSince(alternativeTransitUpdatedAt) <= 120 ? alternativeTransitSeconds : nil
    }
    func ridingEstimates(_ option: JourneyOption, at suppliedDate: Date) -> [RidingTimeEstimate] {
        let date = clock(suppliedDate)
        if let trip = contextualTrip(option, at: date), let metadata = lastMetadata {
            let held = heldSeconds(option, at: date)
            return forecast.plannedRidingEstimates(trip, metadata: metadata, estimates: held > 0 ? scheduledSnapshot.estimates : latestSnapshot.estimates,
                walkingDurations: option.walks.map(\.duration), preferences: preferences, at: date.addingTimeInterval(held),
                departures: boardingDepartures(trip.rides, at: date, held: held))
        }
        return option.rides.enumerated().map { index, _ in
            RidingTimeEstimate(seconds: option.trip?.rideSeconds[index] ?? 0, evidence: .typical, observedVehicles: 0)
        }
    }
    /// How long the rider stays before setting out for a train that leaves much later. The way to it is timed from
    /// then, on timetables alone: what is on the road now says nothing about tomorrow morning.
    func heldSeconds(_ option: JourneyOption, at date: Date, riding: [Double]? = nil) -> Double {
        guard let trip = option.trip, option.walks.count == trip.rides.count + 1 else { return 0 }
        return TripRanking.heldSeconds(trip, at: date, walkingDurations: option.walks.map(\.duration), ridingDurations: riding)
    }
    /// Counted from when the rider sets out, `held` seconds after `date`.
    func boardingDepartures(_ rides: [TransitRide], at asked: Date, held: Double = 0) -> [[BoardingDeparture]] {
        guard let metadata = lastMetadata else { return [] }
        let date = asked.addingTimeInterval(held), latestSnapshot = held > 0 ? scheduledSnapshot : self.latestSnapshot
        let second = Int(date.timeIntervalSince1970), scheduled = scheduledDeparture == nil && held == 0 ? "now" : "planned"
        return rides.map { ride in
            guard ride.route.mode == .bus else { return [] }
            let key = "\(ride.id)|\(second)|\(scheduled)"
            if let cached = departuresCache[key] { return cached }
            let value = forecast.departures(for: ride, metadata: metadata, snapshot: latestSnapshot, at: date)
            if departuresCache.count >= 400 { departuresCache.removeAll(keepingCapacity: true) }
            departuresCache[key] = value
            return value
        }
    }
    func contextualTrip(_ option: JourneyOption, at date: Date, riding: [Double]? = nil) -> TransitTrip? {
        guard let trip = option.trip else { return nil }
        guard option.walks.count == trip.rides.count + 1 else { return trip }
        // Behind the first bus of the morning, the metro keeps the service planned for then, not the one of tonight.
        if trip.forTheMorning, trip.rides.first?.route.mode == .bus, TripRanking.evening(at: date) { return trip }
        return trip.replacingRides(contextualRides(trip.rides,
            walking: option.walks.enumerated().map { $0.element.duration ?? trip.planningWalkSeconds[$0.offset] },
            riding: riding ?? trip.rideSeconds, transferDistances: trip.transferDistances, at: date, held: heldSeconds(option, at: date, riding: riding)))
    }
    func contextualRides(_ source: [TransitRide], walking: [Double], riding: [Double],
                         transferDistances: [Double], at suppliedDate: Date, onboardFirst: Bool = false, held: Double = 0) -> [TransitRide] {
        let date = clock(suppliedDate).addingTimeInterval(held), latestSnapshot = held > 0 ? scheduledSnapshot : self.latestSnapshot
        guard let metadata = lastMetadata, walking.count == source.count + 1, riding.count == source.count else { return source }
        var rides = source, cursor = 0.0
        for index in rides.indices {
            if onboardFirst && index == 0 { cursor += riding[index]; continue }
            cursor += walking[index]
            if rides[index].route.mode != .bus, rides[index].train == nil {
                rides[index].railService = metadata.metro.combinedService(routeID: rides[index].route.id, direction: rides[index].direction,
                    from: rides[index].boarding.stationID, to: rides[index].alighting.stationID, at: date.addingTimeInterval(cursor))
            }
            var arrivals = rides.map { latestSnapshot.estimates.value(routeID: $0.route.parentID, stopID: $0.boarding.id, at: date) }
            if onboardFirst { arrivals[0] = 0 }
            let timing = TripRanking.assess(riding: riding, walking: walking, arrivals: arrivals, preferences: preferences,
                minimumServiceWaits: rides.map { $0.route.minimumServiceWait(direction: $0.direction, at: date, fullRouteSeconds: $0.fullRouteSeconds) },
                services: rides.map { $0.railService ?? $0.route.servicePlans[$0.direction]?.service(at: date) },
                boardingOffsets: rides.map(\.boardingOffsetSeconds), at: date,
                boardingBuffers: ConnectionTiming.buffers(rides: rides, walking: walking, transferDistances: transferDistances),
                departures: boardingDepartures(rides, at: date.addingTimeInterval(-held), held: held), trains: rides.map { $0.train?.departure })
            cursor += timing.waits[index].seconds + riding[index]
        }
        return rides
    }
    func duration(_ option: JourneyOption, at suppliedDate: Date) -> JourneyDuration? {
        let date = clock(suppliedDate)
        guard option.verified, option.walkIssue == nil else { return nil }
        let bucket = Int(floor(date.timeIntervalSince1970 / 5))
        let walks = option.walks.map(\.duration), from = option.walks.map(\.from), to = option.walks.map(\.to)
        let station = option.walks.reduce(0) { $0 + $1.stationAllowance }
        let handling = option.walks.compactMap(\.bike).reduce(0) { $0 + $1.handlingSeconds }
        if let cached = durationCache[option.id], cached.bucket == bucket,
           cached.walks == walks, cached.from == from, cached.to == to,
           cached.riding == option.trip?.rideSeconds ?? [], cached.cycling == option.cyclingSeconds,
           cached.station == station, cached.handling == handling { return cached.value }
        guard let value = calculateDuration(option, at: date) else { return nil }
        if durationCache.count >= 100 { durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true) }
        durationCache[option.id] = CachedDuration(bucket: bucket, walks: walks, from: from, to: to,
            riding: option.trip?.rideSeconds ?? [], cycling: option.cyclingSeconds, station: station, handling: handling, value: value)
        return value
    }
    private func calculateDuration(_ option: JourneyOption, at date: Date) -> JourneyDuration? {
        guard option.verified, option.walkIssue == nil else { return nil }
        let estimates = ridingEstimates(option, at: date)
        let riding = estimates.map(\.seconds)
        if let trip = contextualTrip(option, at: date, riding: riding) {
            let assessment = TripRanking.assessment(trip, estimates: latestSnapshot.estimates, at: date,
                preferences: preferences, walkingDurations: option.walks.map(\.duration), ridingDurations: riding,
                ridingSpreads: estimates.map(\.spreadSeconds), departures: boardingDepartures(trip.rides, at: date, held: heldSeconds(option, at: date, riding: riding)))
            var duration = JourneyDuration(assessment: assessment, riding: riding)
            // On the way already, and for a trip of another hour, nobody is still at home.
            if !started, !evaluatingRemainingJourney, scheduledDeparture == nil {
                duration.haste = TripRanking.haste(trip, assessed: assessment, estimates: latestSnapshot.estimates, at: date, preferences: preferences,
                    walkingDurations: option.walks.map(\.duration), ridingDurations: riding, ridingSpreads: estimates.map(\.spreadSeconds),
                    departures: boardingDepartures(trip.rides, at: date))
            }
            duration.changes = TripRanking.changes(trip, assessed: assessment, estimates: latestSnapshot.estimates, at: date, preferences: preferences,
                walkingDurations: option.walks.map(\.duration), ridingDurations: riding, ridingSpreads: estimates.map(\.spreadSeconds),
                departures: boardingDepartures(trip.rides, at: date), relief: relief(for: trip.rides, at: date))
            duration.cyclingSeconds = option.cyclingSeconds
            duration.cyclingHandlingSeconds = option.walks.compactMap(\.bike).reduce(0) { $0 + $1.handlingSeconds }
            duration.stationSeconds = option.walks.reduce(0) { $0 + $1.stationAllowance }
            duration.drivingSeconds = option.walks.reduce(0) { $0 + $1.drivingSeconds }
            duration.hailingSeconds = option.walks.reduce(0) { $0 + $1.hailSeconds }
            duration.ridingEvidence = RidingTimeEstimate.weakest(estimates)
            return duration
        }
        var duration = JourneyDuration(riding: [], walking: option.walks.compactMap(\.duration), arrivals: [], at: date)
        duration.cyclingSeconds = option.cyclingSeconds
        duration.cyclingHandlingSeconds = option.walks.compactMap(\.bike).reduce(0) { $0 + $1.handlingSeconds }
        duration.stationSeconds = option.walks.reduce(0) { $0 + $1.stationAllowance }
        duration.drivingSeconds = option.walks.reduce(0) { $0 + $1.drivingSeconds }
        duration.hailingSeconds = option.walks.reduce(0) { $0 + $1.hailSeconds }
        return duration
    }
    /// The other buses that go from the same stop to the same place.
    func companions(of ride: TransitRide, in metadata: TransitMetadata) -> [TransitRide] {
        if companionRides.revision != metadata.revision { companionRides = (metadata.revision, [:]) }
        if let known = companionRides.rides[ride.id] { return known }
        let found = metadata.companions(of: ride)
        companionRides.rides[ride.id] = found
        return found
    }
    /// How long they are in coming, for a change that may fail.
    func relief(for rides: [TransitRide], at date: Date) -> (Int, Double) -> Double? {
        { [weak self] index, seconds in
            guard let self, let metadata = lastMetadata, rides.indices.contains(index), rides[index].route.mode == .bus else { return nil }
            return CompanionBus.wait(companions(of: rides[index], in: metadata), metadata: metadata, from: date.addingTimeInterval(seconds))
        }
    }
    func connectionStarts(_ option: JourneyOption, at suppliedDate: Date) -> [Double] {
        let date = clock(suppliedDate)
        guard let trip = option.trip else { return [0] }
        guard option.walks.count == trip.rides.count + 1 else { return Array(repeating: 0, count: option.walks.count) }
        let rides = ridingEstimates(option, at: date).map(\.seconds)
        let assessment = TripRanking.assessment(trip, estimates: latestSnapshot.estimates, at: date,
            preferences: preferences, walkingDurations: option.walks.map(\.duration), ridingDurations: rides,
            departures: boardingDepartures(trip.rides, at: date, held: heldSeconds(option, at: date, riding: rides)))
        var cursor = assessment.heldSeconds, starts: [Double] = []
        for index in option.walks.indices {
            starts.append(cursor)
            cursor += option.walks[index].duration ?? trip.planningWalkSeconds[index]
            if rides.indices.contains(index) { cursor += assessment.waits[index].seconds + rides[index] }
        }
        return starts
    }
    func supplyRisk(_ option: JourneyOption, at suppliedDate: Date) -> Double {
        let date = clock(suppliedDate)
        guard option.cycles else { return 0 }
        let starts = connectionStarts(option, at: date)
        return option.walks.enumerated().reduce(0) { result, item in
            guard let bike = item.element.bike else { return result }
            return result + BikeRouting.supplyPenalty(bike.connection, availability: bikeAvailability,
                pickupAfter: starts.indices.contains(item.offset) ? starts[item.offset] : 0, at: date)
        }
    }
    /// The checked routes a rider can take now.
    private func usableRoutes(at date: Date) -> [JourneyOption] {
        let usable = verifiedPool.filter { $0.verified && $0.walkIssue == nil && unavailableBoarding($0) == nil }
        // Nobody is sent out at midnight to wait at a stop until morning, when a trip of the morning gets there too.
        let stranded = Set(TripRanking.stranding(usable.compactMap { option in duration(option, at: date).map { (option.id, $0) } }))
        return usable.filter { !stranded.contains($0.id) }
    }
    func recommendations(at suppliedDate: Date) -> [JourneyOption] {
        let date = clock(JourneyDuration.previewDate(suppliedDate))
        let valid = usableRoutes(at: date)
        let hasTransit = valid.contains { !$0.rides.isEmpty }
        var metrics: [JourneyChoice] = []
        for option in valid {
            guard let timing = duration(option, at: date) else { continue }
            let legs = option.walks.indices.filter { option.walks[$0].bike != nil }.map(String.init).joined(separator: "-")
            let group = option.taxiOnly ? "taxi" : (option.trip?.familyID ?? (option.cycles ? "cycling" : "walking")) + "|bikes:" + legs
            metrics.append(JourneyChoice(id: option.id, group: group, elapsed: timing.totalSeconds,
                walking: timing.onFootSeconds, waiting: timing.waitingOnTheWay,
                transfers: max(0, option.rides.count - 1), rentals: option.walks.filter { $0.bike != nil }.count,
                unknownWaits: timing.unknownWaits, supplyRisk: supplyRisk(option, at: date), preferences: preferences,
                transitLed: isTransitLed(option,timing:timing,hasTransit:hasTransit), fare: option.trainFare, expense: option.expense(at: date), coach: !option.coaches.isEmpty,
                trunk: option.coaches.first?.route.parentID, corridor: option.trip?.corridorID.map { $0 + "|bikes:" + legs }, ending: option.trip?.endingID,
                lines: option.trip?.linesID.map { $0 + "|bikes:" + legs }, drives: option.walks.contains(where: \.drives), hailed: option.hailed, idle: timing.idleSeconds, haste: timing.haste, change: timing.change))
        }
        metrics = JourneyChoiceRanking.weighed(metrics)
        hastes = Dictionary(metrics.compactMap { choice in choice.hurry.map { (choice.id, $0) } }, uniquingKeysWith: { first, _ in first })
        let byID = Dictionary(uniqueKeysWithValues: valid.map { ($0.id, $0) })
        // The verdict of a search is strict; after it, what is shown stays until another way is really quicker. Looking
        // for bicycles again every minute is no new search.
        let listed = verdictGiven ? options.map(\.id) : []
        var ranked = JourneyChoiceRanking.recommended(metrics, listed: listed).compactMap { byID[$0] }
        if !constraints.isEmpty {
            let kept = ranked.filter(constraints.allows)
            let unmet = kept.isEmpty && !ranked.isEmpty && !planning && !checkingWalks
            if constraintsUnmet != unmet { constraintsUnmet = unmet }
            if !kept.isEmpty { ranked = kept }
        } else if constraintsUnmet { constraintsUnmet = false }
        let wanted: [JourneyOption]
        switch preferredMode {
        case .any: return ranked
        case .cycling: wanted = valid.filter(\.bikeOnly).filter(constraints.allows)
        case .walking: wanted = valid.filter(\.walkingOnly)
        // All the way first, then the one that only goes as far as the metro.
        case .taxi: wanted = valid.filter(\.hailed)
        }
        let fastest = wanted.sorted { (duration($0, at: date)?.totalSeconds ?? .infinity) < (duration($1, at: date)?.totalSeconds ?? .infinity) }
        let ids = Set(fastest.map(\.id))
        return fastest + ranked.filter { !ids.contains($0.id) }
    }
    private func isTransitLed(_ option: JourneyOption, timing: JourneyDuration, hasTransit: Bool = true) -> Bool {
        let bikes = option.walks.compactMap(\.bike)
        // With no transit leg available, a short local ride can still beat a long walk.
        if !hasTransit, option.bikeOnly, bikes.count == 1,
           TransitBikePolicy.isLocalFeeder(bikes[0].connection) { return true }
        return TransitBikePolicy.isTransitLed(transitSeconds:timing.ridingSeconds,
            rideSeconds:bikes.map(\.rideSeconds),rideMeters:bikes.map(\.rideMeters))
    }
    func labels(for result: [JourneyOption], recommendedOption: JourneyOption?, at date: Date) -> [String: String] {
        let recommended = recommendedOption.flatMap { duration($0, at: date) }
        // A taxi is nearly always the fastest; the word is for the fastest of the others.
        let durations = result.filter { !$0.hailed }.compactMap { duration($0, at: date) }
        // A total without its unknown waits looks short; only known totals are compared.
        let fastest = durations.filter { $0.unknownWaits == 0 }.map(\.totalSeconds).min() ?? .infinity
        let shortestWalk = result.filter { !$0.hailed }.compactMap { duration($0, at: date)?.onFootSeconds }.min() ?? .infinity
        var labels: [String: String] = [:]
        for option in result {
            if option.hailed { labels[option.id] = option.taxiOnly ? "計程車" : "計程車接駁"; continue }
            if option.cycles, let timing = duration(option,at:date), !isTransitLed(option,timing:timing,hasTransit:result.contains { !$0.rides.isEmpty }) {
                labels[option.id] = option.bikeOnly ? "騎 YouBike" : option.walks.filter({ $0.bike != nil }).count > 1 ? "多次借還" : "騎乘較多"
                continue
            }
            if option.id == recommendedOption?.id {
                labels[option.id] = option.bikeOnly ? "騎 YouBike" : option.walkingOnly ? "步行即可" : "推薦"
                continue
            }
            if option.bikeOnly { labels[option.id] = "騎 YouBike"; continue }
            if option.cycles { labels[option.id] = "YouBike 接駁"; continue }
            if recommendedOption?.cycles == true { labels[option.id] = "免騎車"; continue }
            if let timing = duration(option, at: date), let recommended {
                if timing.unknownWaits == 0, recommended.unknownWaits == 0,
                   timing.totalSeconds < recommended.totalSeconds - 60, timing.totalSeconds <= fastest + 30 { labels[option.id] = "較快" }
                else if let fare = option.trainFare, let other = recommendedOption?.trainFare, fare <= other - 50 { labels[option.id] = "票價較低" }
                else if timing.onFootSeconds < recommended.onFootSeconds - 120, timing.onFootSeconds <= shortestWalk + 30 { labels[option.id] = "少走路" }
                else if option.rides.count == 1 { labels[option.id] = "直達" }
                else { labels[option.id] = option.rides.count < (recommendedOption?.rides.count ?? 0) ? "少轉乘" : "轉乘" }
            }
        }
        return labels
    }
    /// Nothing is recommended before every route has been compared: the first one found, often a slower
    /// bus, leads the list for a few seconds until the metro has been checked too.
    func shownLabel(_ option: JourneyOption) -> String? {
        optionLabels[option.id].map { $0 == "推薦" && checkingWalks ? "比較中" : $0 }
    }
    /// Seconds a route has to stay the better one before it is recommended instead.
    static let patience = 30.0
    /// Whether a bus three minutes away can still be caught changes with every reading, and the trip with it, by minutes.
    /// Such a route took the recommendation for a moment and then kept it. A clear gain and a route found only now do not
    /// wait, nor does anything once the recommended one cannot be taken: its last bus gone, its bicycles out.
    /// A gain that hangs on a change is never clear: whether that bus, a quarter of an hour away, can be caught goes back
    /// and forth with its own time, and nobody has to hurry for it.
    private func steadied(_ ranked: [JourneyOption], at date: Date) -> [JourneyOption] {
        guard verdictGiven, let best = ranked.first, let shown = options.first, shown.id != best.id, comparedRoutes.contains(best.id),
              let leader = usableRoutes(at: clock(date)).first(where: { $0.id == shown.id }), constraints.allows(leader),
              supplyRisk(leader, at: date).isFinite, let now = duration(leader, at: date), let next = duration(best, at: date),
              now.waits.dropFirst().contains(where: \.missedNext) || next.change != nil ||
              !JourneyRevisionPolicy.shouldOffer(current: weight(leader, now), alternative: weight(best, next), currentUsable: true) else { challenger = nil; return ranked }
        if challenger?.id != best.id { challenger = (best.id, steadyClock) }
        if patienceOver { challenger = nil; return ranked }
        return [leader] + ranked.filter { $0.id != leader.id }
    }
    /// The time a route takes, and what it risks: a bus that is about to leave, a change that may fail. What decides
    /// whether another one is better enough to take its place.
    private func weight(_ option: JourneyOption, _ timing: JourneyDuration) -> Double {
        timing.totalSeconds + (hastes[option.id]?.seconds ?? 0) + (timing.change?.seconds ?? 0)
    }
    private var steadyClock: Date {
#if DEBUG
        if let fixtureClock { return fixtureClock }
#endif
        return Date()
    }
    /// Whether the better route has stayed so for long enough.
    var patienceOver: Bool { challenger.map { steadyClock.timeIntervalSince($0.since) >= Self.patience } ?? false }
    /// `patiently` is for news from the feeds; what the rider asks for is answered at once.
    func publishRecommendations(patiently: Bool = true) {
        // The screen stalled up to a second while planning; work on the main thread that takes long is
        // recorded with how long, so the next diagnostics show which step it was.
        let began = ProcessInfo.processInfo.systemUptime
        defer { Self.recordSlow("publish", since: began) }
        alignToDeadline()
        let date = JourneyDuration.previewDate(Date())
        if !started { rollTrains(at: date) }
        let fresh = recommendations(at: date), ranked = patiently ? steadied(fresh, at: date) : fresh
        comparedRoutes = Set(verifiedPool.map(\.id))
        // The first usable card is kept steady under the reader's finger, but not at any cost:
        // an 88-minute bus must not stay on top of a 39-minute route found seconds later.
        // Once everything has been compared, the recommendation takes the card however small its lead,
        // unless the rider has picked a route. Never while navigating: the active route is their commitment.
        let settled = awaitingVerdict && !checkingWalks && !planning
        if settled { awaitingVerdict = false }
        if !planning, !checkingWalks { verdictGiven = true }
        let retained = !started && selectionConfirmed && !selectionChosen ? selected : nil
        if let current = retained, let best = ranked.first, best.id != current.id {
            if settled { selectionConfirmed = false }
            else if let shown = duration(current, at: date), let faster = duration(best, at: date),
                    JourneyRevisionPolicy.shouldOffer(current: weight(current, shown), alternative: weight(best, faster), currentUsable: true) {
                selectionConfirmed = false
            }
        }
        // Previewing a result must not cancel discovery of later alternatives. Keep
        // the inspected route available even if it falls outside the new top three.
        var result = ranked
        if selectionConfirmed, let inspected = selected, !result.contains(where: { $0.id == inspected.id }) {
            result.append(inspected)
        }
        let previousSelection = selectedID
        if !readingAll, !selectionConfirmed || settled && !selectionChosen { ranksNext = true }
        // By transit only: a taxi that leads at night says nothing about the metro.
        morningLeads = (result.first { !$0.taxiOnly } ?? result.first).flatMap { duration($0, at: date) }.map(\.overnight) ?? false
        listedTimings = Dictionary(result.compactMap { option in standing(option, at: date).map { (option.id, $0) } }, uniquingKeysWith: { first, _ in first })
        options = result; optionLabels = labels(for: result, recommendedOption: ranked.first, at: date)
        listedRushes = rushes(among: result)
        let comparisons = result.compactMap { measured($0, at: date) }
        // The recommendation says why it leads; every other route says what it gains and what it
        // costs against the recommendation (「快 2 分，要借還 YouBike」), as a rider would weigh them.
        let lead = comparisons.first { $0.id == ranked.first?.id }
        optionReasons = Dictionary(uniqueKeysWithValues: comparisons.compactMap { choice in
            if let lead, choice.id != lead.id {
                return JourneyChoiceRanking.tradeoff(for: choice, versus: lead).map { (choice.id, $0) }
            }
            // The best there is, and its bus is about to go: that is what the rider has to know.
            if hastes[choice.id]?.presses == true { return (choice.id, AppText.text("現在出發才趕得上")) }
            if choice.change?.presses == true { return (choice.id, AppText.text("轉車時間很緊")) }
            // A taxi leads where nothing else runs for hours: 「少走 20 分」 is not why.
            guard choice.group != "taxi", let other = comparisons.first(where: { $0.id != choice.id }),
                  let reason = JourneyChoiceRanking.reason(for: choice, comparedTo: other) else { return nil }
            return (choice.id, reason)
        })
        // The recommendation is always first. Keep the inspected page selected by ID,
        // rather than freezing the entire list in its old arrival order.
        comparisonChanged = selectionConfirmed && selectedID != ranked.first?.id
        if !selectionConfirmed { selectedID = result.first?.id }
        if previousSelection != selectedID { mapRevision += 1 }
        noteBetterRoute(ranked.first, replaced: retained, at: date)
    }
    func refreshRecommendations() {
        guard !started else { return }
        if !checkingWalks, !verifiedPool.isEmpty {
            selectionConfirmed = false; selectionChosen = false; ranksNext = true; publishRecommendations(patiently: false)
            // Asking for the recommendation is choosing it: later updates do not swap it again.
            if let selected { select(selected) }
        } else if let metadata = lastMetadata { plan(metadata: metadata) }
    }
    func startAlternativeTransit(from: Coordinate, to: Coordinate, token: UUID) {
        alternativeTask?.cancel()
        alternativeTask = Task { [weak self] in
            guard let self else { return }
            let request = MKDirections.Request()
            request.source = TravelPlace(name: "出發地", address: "", coordinate: from).mapItem
            request.destination = TravelPlace(name: "目的地", address: "", coordinate: to).mapItem
            let requestedAt = clock(Date())
            request.transportType = .transit; request.departureDate = requestedAt
            let operation = MKDirections(request: request); directions.append(operation)
            defer { directions.removeAll { $0 === operation } }
            if let response = try? await DirectionsRequestGate.shared.calculateETA(operation, priority: .alternatives), !Task.isCancelled, token == generation,
               response.transportType == .transit, response.expectedTravelTime.isFinite, response.expectedTravelTime > 0 {
                alternativeTransitSeconds = max(response.expectedTravelTime, response.expectedArrivalDate.timeIntervalSince(requestedAt))
                alternativeTransitUpdatedAt = Date()
            }
        }
    }
}

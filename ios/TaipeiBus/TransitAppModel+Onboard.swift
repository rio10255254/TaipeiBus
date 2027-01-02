import SwiftUI
import Combine
import UIKit
import TransitCore

// Waiting and riding: what comes next, how long it takes, and which vehicle the rider is on.
extension TransitAppModel {
    private func heldOnboardSeconds(_ ride: TransitRide, at date: Date) -> Double? {
        guard let onboardArrival, onboardArrival.rideID == ride.id,
              date.timeIntervalSince(onboardArrival.at) >= -2 else { return nil }
        // A brief gap may consume the next few seconds. A long outage must not
        // count a potentially stopped bus all the way to a fabricated arrival,
        // or restart the full ride when a five-minute cache expires.
        let elapsed = min(30,max(0,date.timeIntervalSince(onboardArrival.at)))
        return max(60,onboardArrival.arrival.timeIntervalSince(onboardArrival.at)-elapsed)
    }

    /// The journey card, Live Activity and reminder use this same estimate.
    /// Retained geometry freezes known progress during a gap; it never restarts
    /// the full ride or counts a missing GPS report as an observed arrival.
    func busRemaining(_ ride: TransitRide, at date: Date) -> (seconds: Double, estimatedPosition: Bool) {
        if let progress = onboardProgress, progress.rideID == ride.id,
           progress.hasConfirmedProgress, progress.isFresh(at: date), progress.source == .phone {
            let seconds = arrivalForecast.ridingEstimate(ride, metadata: metadata, at: date, progress: progress, estimates: snapshot.estimates).seconds
            onboardArrival = (ride.id,date.addingTimeInterval(seconds),date)
            return (seconds,false)
        }
        if let bus = onboardVehicle(for: ride), bus.hasReliablePosition(at: date),
           let journey = metadata.journey(routeID: bus.routeID, direction: bus.direction),
           let progress = journey.progress(stopID: ride.alighting.id, vehicle: bus, at: date) {
            if progress.distance < -20 { return (0,false) }
            if let prediction = arrivalForecast.prediction(bus, stopID: ride.alighting.id, metadata: metadata,
                    at: date, allowTypicalWhenStopped: true) {
                onboardArrival = (ride.id,date.addingTimeInterval(prediction.seconds),date)
                return (prediction.seconds,false)
            }
        }
        if let held = heldOnboardSeconds(ride, at: date) { return (held,true) }
        if let progress = onboardProgress, progress.rideID == ride.id, progress.hasConfirmedProgress {
            return (max(60,arrivalForecast.ridingEstimate(ride, metadata: metadata, at: date, progress: progress, estimates: snapshot.estimates).seconds),true)
        }
        let planned = arrivalForecast.ridingEstimate(ride, metadata: metadata, at: boardedAt ?? date).seconds
        return (max(60,planned - max(0,date.timeIntervalSince(boardedAt ?? date))),true)
    }

    /// Reads the notices when the last read is older than half an hour; true when there are notices to use.
    @discardableResult func refreshNotices() async -> Bool {
        if let noticesReadAt, Date().timeIntervalSince(noticesReadAt) < 1800 { return true }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6; configuration.timeoutIntervalForResource = 8
        configuration.httpShouldSetCookies = false; configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        guard let result = try? await session.data(from: OfficialNotices.feedURL),
              let response = result.1 as? HTTPURLResponse, response.statusCode == 200,
              response.url.map(OfficialNotices.trusted) == true, result.0.count <= OfficialNotices.maximumBytes,
              let notices = try? OfficialNotices.parse(result.0) else { return noticesReadAt != nil }
        recentNotices = notices; noticesReadAt = Date()
        return true
    }

    /// A recent notice that names one of an option's bus routes, such as a detour for a marathon.
    func noticeWarning(_ option: JourneyOption) -> (route: String, notice: OfficialNotice)? {
        guard !recentNotices.isEmpty else { return nil }
        for ride in option.rides where ride.route.mode == .bus {
            if let notice = OfficialNotices.mentioning(route: ride.route.name, in: recentNotices) { return (ride.route.localizedName, notice) }
        }
        return nil
    }

    /// The official fare of an option's rides for the rider's ticket type, electronic ticket, after the
    /// metro↔bus transfer discount: 「車資 35 元」, or 「車資 35 元起」 when a ride's fare is not known (「＋客運」 for a coach). With
    /// a TPASS pass that covers the rides it reads 「TPASS 月票涵蓋」. Nil for walking or YouBike alone.
    func fareLabel(_ option: JourneyOption) -> String? {
        if option.hailed {
            // The meter's estimate, with the tickets of the rest of the way: one number for the whole trip.
            guard let taxi = option.taxiFare(at: planner.clock(Date())) else { return nil }
            if option.taxiOnly { return AppText.text("車資約 %@ 元", String(taxi)) }
            let rest = FareTable.shared.estimate(option.rides, metadata: metadata, cycledAfter: [], fareClass: fareClass, pass: tpassOn)
            return rest.map { AppText.text($0.complete ? "車資約 %@ 元" : "車資約 %@ 元起", String(taxi + $0.total)) }
        }
        // walks[i + 1] is the way from ride i to the next; a YouBike ride there breaks the transfer.
        let cycled = Set(option.rides.indices.filter { option.walks.indices.contains($0 + 1) && option.walks[$0 + 1].bike != nil })
        guard let fare = FareTable.shared.estimate(option.rides, metadata: metadata, cycledAfter: cycled,
                                                   fareClass: fareClass, pass: tpassOn) else { return nil }
        if tpassOn, fare.total == 0 { return fare.complete ? AppText.text("TPASS 月票涵蓋") : AppText.text("TPASS 涵蓋部分路段") }
        if fare.complete { return AppText.text("車資 %@ 元", String(fare.total)) }
        // A coach costs far more than the metro ride before it: 「20 元起」 would read as the price of the trip.
        return option.coaches.isEmpty ? AppText.text("車資 %@ 元起", String(fare.total)) : AppText.text("車資 %@ 元＋客運", String(fare.total))
    }

    /// What the fare labels are worked out for, in Chinese for the voice assistant to say with them:
    /// 「悠遊卡學生票，已扣捷運公車轉乘優惠」, or 「TPASS 月票…」 when the pass is on.
    var fareDescription: String {
        if tpassOn { return "TPASS 月票，北北基桃的捷運、輕軌與市區公車不另收費" }
        return "悠遊卡\(fareClass.ticketName)，已扣捷運公車轉乘優惠"
    }
    func journeyDuration(_ option: JourneyOption, at suppliedDate: Date) -> JourneyDuration? {
        let key = [option.id, String(Int(suppliedDate.timeIntervalSince1970)), planner.selectedID ?? "",
                   String(planner.started), String(planner.stepIndex), String(walkingMapIndex ?? -1),
                   String(planner.mapRevision), String(planner.walkingRevision), String(snapshot.revision),
                   String(location.revision), String(metroRevision), String(anchorRevision)].joined(separator: "|")
        if let known = durationMemo[key] { return known }
        let value = computeJourneyDuration(option, at: suppliedDate)
        if durationMemo.count > 48 { durationMemo.removeAll(keepingCapacity: true) }
        durationMemo[key] = value
        return value
    }
    private func computeJourneyDuration(_ option: JourneyOption, at suppliedDate: Date) -> JourneyDuration? {
#if DEBUG
        let date = ProcessInfo.processInfo.arguments.contains("--preview-mixed-planning")
            ? ISO8601DateFormatter().date(from:"2026-10-09T04:00:00Z")! : planner.started ? suppliedDate : JourneyDuration.previewDate(suppliedDate)
#else
        let date = planner.started ? suppliedDate : JourneyDuration.previewDate(suppliedDate)
#endif
        guard option.verified, option.walkIssue == nil else { return nil }
        if option.id != planner.selectedID || (!planner.started && walkingMapIndex == nil) {
            return planner.duration(option, at: date)
        }
        if planner.arrived { return JourneyDuration(riding: [], walking: [0], arrivals: [], at: date) }
        let index: Int
        let onboard: Bool
        switch planner.currentStep {
        case .ride(let i): index = i; onboard = true
        case .walk(let i): index = i; onboard = false
        case nil: return planner.duration(option, at: date)
        }
        // A ride is timed for the hour it starts in: the first bus of five o'clock, waited for since four, is not one of four.
        let timed = remainingDuration(option, from: index, onboard: onboard, at: date), waiting = timed?.waits.map(\.seconds) ?? []
        return waiting.contains { $0 > 600 } ? remainingDuration(option, from: index, onboard: onboard, at: date, waiting: waiting) : timed
    }
    private func remainingDuration(_ option: JourneyOption, from index: Int, onboard: Bool, at date: Date, waiting: [Double] = []) -> JourneyDuration? {
        var remainingRides = Array(option.rides.dropFirst(index))
        // Each later ride is timed for when it starts, after the walks, waits and rides before it.
        let walksAhead = Array(option.walks.dropFirst(index)).map(\.duration)
        var elapsed = 0.0
        let rideEstimates = remainingRides.enumerated().map { offset, ride -> RidingTimeEstimate in
            elapsed += offset == 0 && onboard ? 0 : walksAhead.indices.contains(offset) ? walksAhead[offset] ?? 0 : 0
            if waiting.indices.contains(offset) { elapsed += waiting[offset] }
            let value = arrivalForecast.ridingEstimate(ride, metadata: metadata, at: date,
                travellingAt: date.addingTimeInterval(elapsed), estimates: snapshot.estimates)
            elapsed += value.seconds
            return value
        }
        rideTimesAhead = Dictionary(zip(remainingRides.map(\.id), rideEstimates), uniquingKeysWith: { first, _ in first })
        var riding = rideEstimates.map(\.seconds)
        var walking = Array(option.walks.dropFirst(index)).compactMap(\.duration)
        guard walking.count == riding.count + 1 else { return nil }
        var cycling = option.walks.dropFirst(index).compactMap(\.bike).reduce(0) { $0 + $1.cyclingSeconds }
        var handling = option.walks.dropFirst(index).compactMap(\.bike).reduce(0) { $0 + $1.handlingSeconds }
        if !onboard, !walking.isEmpty, planner.walkingLegIndex == index,
           let progress = planner.walkingProgress, progress.hasConfirmedProgress {
            let leg = option.walks[index]
            let stationAllowance = max(0,(leg.duration ?? 0) - (leg.streetDuration ?? leg.duration ?? 0))
            if let bike = leg.bike {
                let remaining = bike.remaining(meters: progress.remainingDistance)
                walking[0] = remaining.total + stationAllowance
                cycling += remaining.cycling - bike.cyclingSeconds
                handling += remaining.handling - bike.handlingSeconds
            } else { walking[0] = progress.remainingSeconds + stationAllowance }
        }
        let driveLeft = onboard ? nil : planner.remainingDrive(at: index)
        if let driveLeft, !walking.isEmpty { walking[0] = driveLeft + option.walks[index].stationAllowance }
        var arrivals = remainingRides.map { snapshot.estimates.value(routeID: $0.route.parentID, stopID: $0.boarding.id, at: date) }
        var positionUncertain = false
        var onboardSpread: Double?
        if onboard, let first = remainingRides.first, !riding.isEmpty {
            if first.route.mode != .bus {
                let remaining = metroRemaining(first, at: date)
                riding[0] = remaining.seconds; positionUncertain = remaining.source == .schedule
            } else {
                let remaining = busRemaining(first, at: date)
                riding[0] = remaining.seconds; positionUncertain = remaining.estimatedPosition
                onboardSpread = remaining.seconds * (remaining.estimatedPosition ? 0.3 : 0.15)
            }
            if let bike = option.walks[index].bike {
                cycling -= bike.cyclingSeconds; handling -= bike.handlingSeconds
            }
            walking[0] = 0; arrivals[0] = 0
        }
        let transfers = Array((option.trip?.transferDistances ?? []).dropFirst(index))
        remainingRides = planner.contextualRides(remainingRides, walking: walking, riding: riding,
            transferDistances: transfers, at: date, onboardFirst: onboard)
        let spreads = zip(rideEstimates, riding).enumerated().map { offset, pair in
            offset == 0 ? onboardSpread ?? pair.1 * pair.0.evidence.spreadFraction : pair.1 * pair.0.evidence.spreadFraction
        }
        var duration = JourneyDuration(riding: riding, walking: walking, arrivals: arrivals,
            minimumServiceWaits: remainingRides.map { $0.route.minimumServiceWait(direction: $0.direction, at: date, fullRouteSeconds: $0.fullRouteSeconds) },
            services: remainingRides.map { $0.railService ?? $0.route.servicePlans[$0.direction]?.service(at: date) },
            boardingOffsets: remainingRides.map(\.boardingOffsetSeconds),
            ridingSpreads: spreads, at: date,
            boardingBuffers: ConnectionTiming.buffers(rides: remainingRides, walking: walking,
                transferDistances: transfers, ridingSpreads: spreads),
            departures: remainingRides.map { arrivalForecast.departures(for: $0, metadata: metadata, snapshot: snapshot, at: date) },
            trains: remainingRides.enumerated().map { onboard && $0.offset == 0 ? nil : $0.element.train?.departure })
        duration.cyclingSeconds = max(0,cycling); duration.cyclingHandlingSeconds = max(0,handling)
        duration.stationSeconds = option.walks.enumerated().reduce(0) { result, item in
            result + (item.offset < index || (onboard && item.offset == index) ? 0 : item.element.stationAllowance)
        }
        let ahead = option.walks.enumerated().filter { $0.offset > index || ($0.offset == index && !onboard) }.map(\.element)
        duration.drivingSeconds = ahead.reduce(0) { $0 + $1.drivingSeconds } + (driveLeft.map { $0 - option.walks[index].drivingSeconds } ?? 0)
        duration.hailingSeconds = ahead.reduce(0) { $0 + $1.hailSeconds }
        duration.positionUncertain = positionUncertain
        duration.ridingEvidence = RidingTimeEstimate.weakest(rideEstimates)
        return duration
    }
    func companions(of ride: TransitRide) -> [TransitRide] {
        if companionRides.revision != metadata.revision { companionRides = (metadata.revision, [:]) }
        if let known = companionRides.rides[ride.id] { return known }
        let found = metadata.companions(of: ride)
        companionRides.rides[ride.id] = found
        return found
    }

    func boardCurrentRide(at date: Date = Date()) {
        clearJourneySuggestion()
        // The bus picked on the map may be another route that goes there too.
        if let ride = planner.activeRide, let bus = selectedVehicle, !metadata.canServe(ride, vehicle: bus),
           let other = companions(of: ride).first(where: { metadata.canServe($0, vehicle: bus) }) { planner.chooseBus(other, insteadOf: ride) }
        guard let ride = planner.activeRide else { return }
        clearWalkingMap()
#if DEBUG
        debugActions.append("board:" + (selectedVehicle?.plate ?? "none") + ":" + String(selectedVehicle.map { metadata.canServe(ride, vehicle: $0) } ?? false))
#endif
        boardedAt = date
        if purchases.hasPro && alightReminderOn {
            Task { [weak self] in
                guard let self, await self.alightReminder.authorize() else { return }
                self.updateAlightReminder()
            }
        }
        if ride.route.mode.isMetro {
            let selected = metroTrain(selectedTrainID)
            if selected.map({ metadata.metro.canServe(ride, patternID: $0.patternID, direction: $0.direction, destinationStationID: $0.destinationStationID) }) != true {
                selectedTrainID = boardingTrain(for: ride, at: Date())?.id
            }
            // Riding a train the app has matched: the chase camera follows it, as it does a boarded bus.
            if metroTrain(selectedTrainID) != nil { metroRevisionForSelection(userInitiated: false) }
            // Where nothing reports the trains, the one timed to be leaving now stands in for the rider's.
            else if let train = scheduledTrain(for: ride, at: ScheduleClock.now.addingTimeInterval(-90)) { followScheduledTrain(train.id, userInitiated: false) }
        }
        boardedVehicle = nil
        if let bus = selectedVehicle, metadata.canServe(ride, vehicle: bus) {
            confirmBoardedVehicle(bus, ride: ride)
        }
        planner.boardCurrentRide()
        onboardArrival = nil; onboardProgress = nil
        passedOnboardStops = nil
        anchorBoardedVehicle(at: date)
    }

    func confirmBoardedVehicle(_ bus: BusVehicle, ride: TransitRide) {
        guard metadata.canServe(ride, vehicle: bus) else { return }
        boardedVehicle = BoardedVehicle(rideID: ride.id, vehicleID: bus.id, plate: bus.plate)
        boardedReport = bus
        trackApproachingVehicle(bus, userInitiated: false)
    }

    func onboardVehicle(for ride: TransitRide) -> BusVehicle? {
        guard let boardedVehicle, boardedVehicle.rideID == ride.id else { return nil }
        return snapshot.vehicles.first { $0.id == boardedVehicle.vehicleID && metadata.canServe(ride, vehicle: $0) }
            ?? riderAnchored.flatMap { $0.id == boardedVehicle.vehicleID && metadata.canServe(ride, vehicle: $0) ? $0 : nil }
    }
    func anchorBoardedVehicle(publish: Bool = true, at now: Date = Date()) {
        guard planner.started, case .ride = planner.currentStep, let ride = planner.activeRide, ride.route.mode == .bus else {
            riderAnchored = nil; boardedReport = nil; passedOnboardStops = nil
            if onboardProgress != nil { onboardProgress = nil }
            location.setRidingNavigation(planner.carLeg != nil); return
        }
        location.setRidingNavigation(true)
        let previouslyConfirmed = onboardProgress?.confirmedAt
        defer {
            if publish, onboardProgress?.confirmedAt != previouslyConfirmed {
                updateAlightReminder(); updateLiveSurfaces()
            }
        }
        if onboardProgress?.rideID != ride.id { onboardProgress = OnboardProgress(ride: ride, metadata: metadata) }
        let riderFix = location.navigationSample(at:now)
        if let riderFix, let boardedAt {
            onboardProgress?.update(coordinate: riderFix.coordinate, accuracy: riderFix.accuracy,
                timestamp: riderFix.timestamp, boardedAt: boardedAt, now: now)
        }
        guard let boardedVehicle, boardedVehicle.rideID == ride.id else { return }
        let index = snapshot.vehicles.firstIndex(where: { $0.id == boardedVehicle.vehicleID })
        let reported = index.map { snapshot.vehicles[$0] }
        guard let bus = reported ?? boardedReport, metadata.canServe(ride, vehicle: bus) else { riderAnchored = nil; return }
        if let reported { boardedReport = reported }
        if bus.hasReliablePosition(at: now), let boardedAt {
            onboardProgress?.update(coordinate: bus.coordinate, accuracy: 15, timestamp: bus.observedAt,
                boardedAt: boardedAt, now: now, maximumAge:90, source:.provider)
        }
        if riderAnchored?.id != bus.id { riderAnchored = nil }
        var next: BusVehicle?
        if let riderFix,
           let line = metadata.line(bus.routeID, direction: bus.direction) {
            next = RiderAnchor.anchor(bus, rider: riderFix.coordinate, accuracy: riderFix.accuracy, fixedAt: riderFix.timestamp,
                                      previous: riderAnchored?.roadMatch, line: line,
                                      journey: metadata.journey(routeID: bus.routeID, direction: bus.direction), now: now)
        }
        if next == nil, var held = riderAnchored, now.timeIntervalSince(held.observedAt) < 90,
           let anchored = held.roadMatch, let reported = bus.roadMatch, bus.travelDirection != 0,
           (anchored.along - reported.along) * Double(bus.travelDirection) > 0 {
            // A stationary phone sends no new fix; keep the rider's last reading instead of
            // stepping back to an older feed report that is behind the bus.
            held.path = [held.coordinate]
            next = held
        }
        guard let next else { riderAnchored = nil; return }
        if riderAnchored?.observedAt == next.observedAt, riderAnchored?.coordinate == next.coordinate,
           reported?.observedAt == next.observedAt { return }
        riderAnchored = next
        if let index { snapshot.vehicles[index] = next } else { snapshot.vehicles.append(next) }
        guard publish else { return }
        anchorRevision += 1
        planner.updateSnapshot(snapshot, forecast: arrivalForecast)
        considerJourneyAlternative()
    }

    /// True while the boarded bus is drawn from the rider's own fix rather than the delayed feed.
    func isRiderAnchored(_ bus: BusVehicle) -> Bool {
        riderAnchored.map { $0.id == bus.id && $0.observedAt == bus.observedAt } ?? false
    }

    func onboardPlate(for ride: TransitRide) -> String? {
        boardedVehicle.flatMap { $0.rideID == ride.id ? $0.plate : nil }
    }
    var hasConfirmedOnboardFollow: Bool {
        guard planner.started, case .ride = planner.currentStep, let ride = planner.activeRide,
              let boardedVehicle, boardedVehicle.rideID == ride.id else { return false }
        return following && selectedVehicleID == boardedVehicle.vehicleID
    }

    func metroArrival(_ ride: TransitRide, at date: Date) -> Int? {
        metroRealtime?.nextArrival(ride: ride, network: metadata.metro, at: date)?.remaining(at: date)
    }
    /// The boarding card's track button: a second tap on the tracked train stops tracking it.
    /// Once on board the selected train times the ride, so it stays selected there.
    /// Whether the map is following this train right now: the button that says 追蹤中.
    func isFollowingTrain(_ id: String) -> Bool { selectedTrainID == id && followingTrain }
    func toggleTrainTracking(_ id: String) {
        // As with buses: a chosen train the map has stopped following (a panned map, or one picked for
        // the rider) starts following again on a tap instead of being let go.
        if isFollowingTrain(id) {
            if boardedAt == nil { selectedTrainID = nil }
            followingTrain = false
        } else {
            selectedTrainID = id; metroRevisionForSelection()
        }
    }
    /// Follow the selected train. A free user who taps it starts a trial look at live trains;
    /// boarding never spends a trial on its own.
    func metroRevisionForSelection(userInitiated: Bool = true) {
        metroRevision += 1
        if !showsLiveTrains, userInitiated { startLiveTrainTrial() }
        guard showsLiveTrains else { followingTrain = false; return }
        followingTrain = true
        guard let id = selectedTrainID, let report = metroTrain(id),
              MetroTrainProjection.pose(report, network: metadata.metro, at: Date()) != nil else { return }
        focusMap(.metroTrain(id))
    }
    /// The train a rider who just confirmed boarding is most likely on: one standing at or just
    /// leaving the boarding platform, otherwise the next one due there.
    func boardingTrain(for ride: TransitRide, at date: Date) -> MetroTrainReport? {
        if let id = metroRealtime?.nextArrival(ride: ride, network: metadata.metro, at: date)?.trainID, let train = metroTrain(id) { return train }
        let metro = metadata.metro
        var best: (train: MetroTrainReport, score: Double)?
        for train in metroTrains where metro.canServe(ride, patternID: train.patternID, direction: train.direction, destinationStationID: train.destinationStationID) {
            guard let pattern = metro.pattern(train.patternID, direction: train.direction),
                  let board = pattern.stationIDs.firstIndex(of: ride.boarding.stationID),
                  let state = train.state(network: metro, at: date), !state.holding else { continue }
            let score: Double
            if state.previousIndex == board, state.atPlatform || state.progress < 0.6 { score = state.atPlatform ? 0 : 20 }
            else if let seconds = MetroTrainTimeline.secondsUntil(board, state: state, pattern: pattern), seconds <= 240 { score = 30 + seconds }
            else { continue }
            if best.map({ score < $0.score }) ?? true { best = (train, score) }
        }
        return best?.train
    }
    /// A sighting-based train can be dropped and re-created after missed sightings; keep the
    /// rider attached to the train that is where theirs should be.
    func reacquireBoardedTrain(at date: Date) {
        guard boardedAt != nil, metroTrain(selectedTrainID) == nil, case .ride(let index) = planner.currentStep,
              let rides = planner.selected?.rides, rides.indices.contains(index), rides[index].route.mode != .bus else { return }
        let ride = rides[index]
        let expected = metroScheduleRemaining(ride, at: date).seconds
        let metro = metadata.metro
        var best: (id: String, error: Double)?
        for train in metroTrains where metro.canServe(ride, patternID: train.patternID, direction: train.direction, destinationStationID: train.destinationStationID) {
            guard let pattern = metro.pattern(train.patternID, direction: train.direction),
                  let board = pattern.stationIDs.firstIndex(of: ride.boarding.stationID),
                  let alight = pattern.stationIDs.firstIndex(of: ride.alighting.stationID),
                  let state = train.state(network: metro, at: date), !state.holding, state.previousIndex >= board, state.previousIndex < alight,
                  let seconds = MetroTrainTimeline.secondsUntil(alight, state: state, pattern: pattern) else { continue }
            let error = abs(seconds - expected)
            if error <= 150, best.map({ error < $0.error }) ?? true { best = (train.id, error) }
        }
        if let best { selectedTrainID = best.id }
    }
    /// The soonest tracked train due at a station that continues to `alighting`.
    func nextTrackedTrain(routeID: String, direction: String, boardingStationID: String, alightingStationID: String?,
                          at date: Date) -> (train: MetroTrainReport, seconds: Double, entering: Bool)? {
        let metro = metadata.metro
        guard let planned = metro.pattern(routeID, direction: direction) else { return nil }
        var best: (train: MetroTrainReport, seconds: Double, entering: Bool)?
        for train in metroTrains where train.direction == direction {
            guard let pattern = metro.pattern(train.patternID, direction: train.direction), pattern.lineID == planned.lineID,
                  let board = pattern.stationIDs.firstIndex(of: boardingStationID), board < pattern.stationIDs.count - 1,
                  let state = train.state(network: metro, at: date),
                  let seconds = MetroTrainTimeline.secondsUntil(board, state: state, pattern: pattern) else { continue }
            if let alightingStationID {
                guard let alight = pattern.stationIDs.firstIndex(of: alightingStationID), alight > board else { continue }
            }
            if best.map({ seconds < $0.seconds }) ?? true { best = (train, seconds, seconds == 0 && !state.holding) }
        }
        return best
    }
    /// A tracked train first, then a single recent sighting projected forward. Past one full
    /// headway an unseen earlier train is likely, so the caller falls back to the headway.
    private func sightingWait(routeID: String, direction: String, boardingStationID: String, alightingStationID: String?,
                              at date: Date, longestGap: Double) -> MetroPlatformEstimate? {
        if let next = nextReportedTrain(routeID: routeID, direction: direction, from: boardingStationID, to: alightingStationID, at: date) {
            let standing = next.train.position(at: ScheduleClock.now).map { $0.atPlatform && next.train.train.stops[$0.previousIndex].stationID == boardingStationID } == true
            return MetroPlatformEstimate(seconds: next.seconds, entering: standing && next.seconds < 60, observedAt: next.train.news?.observedAt ?? date)
        }
        if let tracked = nextTrackedTrain(routeID: routeID, direction: direction, boardingStationID: boardingStationID,
                                          alightingStationID: alightingStationID, at: date), tracked.seconds <= max(120, longestGap) {
            return MetroPlatformEstimate(seconds: tracked.seconds, entering: tracked.entering, observedAt: tracked.train.plan?.lastSeen ?? tracked.train.observedAt)
        }
        guard !metroPlatformEvents.isEmpty else { return nil }
        return MetroPlatformFeed.nextArrival(routeID: routeID, direction: direction, boardingStationID: boardingStationID,
            alightingStationID: alightingStationID, events: metroPlatformEvents, network: metadata.metro, at: date, longestGap: longestGap)
    }
    /// Every train that can carry the rider from boarding to alighting, at their current frequency.
    func metroHeadway(_ ride: TransitRide, at date: Date) -> BusHeadway? {
        guard metadata.metro.isOperating(routeID: ride.route.id, direction: ride.direction, stationID: ride.boarding.stationID, at: date) else { return nil }
        return metadata.metro.combinedService(routeID: ride.route.id, direction: ride.direction,
            from: ride.boarding.stationID, to: ride.alighting.stationID, at: date)?.headway
    }
    /// The next train placed by a recent official platform sighting and official running times.
    func metroPlatformEstimate(_ ride: TransitRide, at date: Date) -> MetroPlatformEstimate? {
        guard ride.route.mode != .bus else { return nil }
        return sightingWait(routeID: ride.route.id, direction: ride.direction, boardingStationID: ride.boarding.stationID,
            alightingStationID: ride.alighting.stationID, at: date, longestGap: metroHeadway(ride, at: date)?.upperSeconds ?? 600)
    }
    /// Official countdown first, then a sighting-based estimate, then the expected wait from the
    /// combined headway (half a headway on average for a rider arriving at a random moment).
    func metroWaitLabel(_ ride: TransitRide, at date: Date) -> String {
        if let run = ride.train { return RailClock.label(run.departure, now: date) }
        if let value = metroArrival(ride, at: date) { return MetroCountdown.label(value) }
        if let estimate = metroPlatformEstimate(ride, at: date) {
            if estimate.entering { return AppText.text("進站中") }
            return estimate.seconds < 45 ? AppText.text("即將進站") : AppText.text("約 %@ 分", max(1, Int((estimate.seconds / 60).rounded())))
        }
        if let next = timetabledWait(serviceID: ride.route.id, stationID: ride.boarding.stationID, direction: ride.direction, to: ride.alighting.stationID, at: date) { return AppText.minutes(next) }
        guard let headway = metroHeadway(ride, at: date) else { return AppText.text("營運時間外") }
        return AppText.text("約 %@ 分", max(1, Int((MetroNetwork.expectedWait(headway).typical / 60).rounded())))
    }
    /// The train the rider boards: the next one, or while they are still on the way to the station the first one they can
    /// reach. 「即將進站」 above a walk of ten minutes only made people run. `seconds` is nil where the headway alone is known.
    func trainInformation(_ ride: TransitRide, at date: Date) -> (label: String, source: String, seconds: Double?) {
        let next: Double?
        if let run = ride.train { next = run.departure.timeIntervalSince(date) + Double(delay(of: run, at: date) ?? 0) * 60 }
        else if let official = metroArrival(ride, at: date) { next = Double(official) }
        else if let estimate = metroPlatformEstimate(ride, at: date) { next = estimate.seconds }
        else { next = timetabledWait(serviceID: ride.route.id, stationID: ride.boarding.stationID, direction: ride.direction, to: ride.alighting.stationID, at: date).map { Double($0) * 60 } }
        if let theirs = reachableTrain(ride, next: next, at: date) { return theirs }
        return (metroWaitLabel(ride, at: date), metroWaitSource(ride, at: date, brief: true), next)
    }
    /// Timed like the rest of the trip, so that it agrees with the arrival. Nil when the next train is theirs, and once
    /// they are at the station, where no position says how far the platform is.
    private func reachableTrain(_ ride: TransitRide, next: Double?, at date: Date) -> (label: String, source: String, seconds: Double?)? {
        guard ride.train == nil, planner.started, case .walk(let index) = planner.currentStep, planner.stillWalking(at: index),
              let option = planner.selected, option.rides.indices.contains(index), option.rides[index].id == ride.id,
              let progress = planner.walkingProgress, let seen = progress.confirmedAt, date.timeIntervalSince(seen) < 90,
              let wait = journeyDuration(option, at: date)?.waits.first, wait.evidence != .unknown, !wait.untilOpening else { return nil }
        let leg = option.walks[index]
        let ready = (leg.bike.map { $0.remaining(meters: progress.remainingDistance).total } ?? progress.remainingSeconds) + leg.stationAllowance
        guard (next ?? 0) < ready else { return nil }
        let source = wait.evidence == .timetable ? AppText.text("依時刻表") : AppText.text("班距推估")
        return (wait.arrivalLabel(readyAt: ready, at: date), AppText.text("可搭班次 · %@", source), ready + wait.seconds)
    }
    /// Where the wait shown above comes from, so an estimate is never read as an official time.
    func metroWaitSource(_ ride: TransitRide, at date: Date, brief: Bool = false) -> String {
        if let run = ride.train {
            let late = delay(of: run, at: date)
            return brief && late == nil ? AppText.text("依時刻表") : Self.trainNote(delay: late)
        }
        if metroArrival(ride, at: date) != nil { return AppText.text("官方下一班列車") }
        if nextReportedTrain(ride, at: date) != nil { return brief ? AppText.text("即時位置") : AppText.text("依列車即時位置推估") }
        if metroPlatformEstimate(ride, at: date) != nil { return brief ? AppText.text("進站推估") : AppText.text("依列車進站紀錄推估") }
        if timetabledWait(serviceID: ride.route.id, stationID: ride.boarding.stationID, direction: ride.direction, to: ride.alighting.stationID, at: date) != nil { return AppText.text("依時刻表") }
        // 「營運時間外」 is no estimate: nothing stands under it.
        guard let headway = metroHeadway(ride, at: date) else { return "" }
        return brief ? AppText.text("班距推估") : AppText.text("班距推估") + " · " + metroFrequencyLabel(headway)
    }
    /// A station departure row: the same order of evidence as a planned ride, for trains that go all the
    /// way to the row's own terminus. A train turning back at 北投 must not read as one arriving for 淡水.
    func metroStationWaitLabel(serviceID: String, direction: String, stationID: String, at date: Date) -> String {
        let metro = metadata.metro
        guard metro.isOperating(routeID: serviceID, direction: direction, stationID: stationID, at: date) else { return AppText.text("營運時間外") }
        let terminus = metro.pattern(serviceID, direction: direction)?.stationIDs.last
        let headway = metro.combinedService(routeID: serviceID, direction: direction, from: stationID, to: terminus, at: date)?.headway
        if let estimate = sightingWait(routeID: serviceID, direction: direction, boardingStationID: stationID,
                alightingStationID: terminus, at: date, longestGap: headway?.upperSeconds ?? 600) {
            if estimate.entering { return AppText.text("進站中") }
            return estimate.seconds < 45 ? AppText.text("即將進站") : AppText.text("約 %@ 分", max(1, Int((estimate.seconds / 60).rounded())))
        }
        if let next = timetabledWait(serviceID: serviceID, stationID: stationID, direction: direction, to: terminus, at: date) { return AppText.minutes(next) }
        guard let headway else { return AppText.text("營運時間外") }
        return metroFrequencyLabel(headway)
    }
    /// Minutes to the next published departure, where the operator publishes them (高雄捷運, 機場捷運, 輕軌).
    private func timetabledWait(serviceID: String, stationID: String, direction: String, to: String?, at date: Date) -> Int? {
        let now = BusServiceWindow.secondsOfDay(at: date) / 60
        guard let next = metadata.metro.combinedService(routeID: serviceID, direction: direction, from: stationID, to: to, at: date)?.departures.first(where: { Double($0) >= now }) else { return nil }
        let wait = Int((Double(next) - now).rounded(.up)); return wait <= 90 ? wait : nil
    }
    /// The soonest arrival among a stop's bus routes, official or by the timetable, or nil when none is on its way.
    func nextArrival(at station: Station, date: Date) -> (route: BusRoute, seconds: Int, label: String)? {
        var best: (route: BusRoute, seconds: Int, label: String)?
        for id in station.stopIDs {
            guard let stop = metadata.stops[id], stop.mode == .bus, let route = metadata.route(at: stop) else { continue }
            let scheduled = metadata.scheduledArrival(stop, at: date, unless: snapshot.estimates)
            guard let seconds = scheduled?.seconds.map({ Int($0) }) ?? snapshot.estimates.value(routeID: stop.routeID, stopID: id, at: date),
                  seconds >= 0, seconds < best?.seconds ?? .max else { continue }
            best = (route, seconds, scheduled?.label ?? EstimateFeed.label(seconds))
        }
        return best
    }
    /// The names of the metro lines that stop here, each once.
    func metroLines(at station: Station) -> String {
        if station.mode.isTrain { return AppText.text(station.mode == .highSpeed ? "高鐵" : "台鐵") }
        var names: [String] = []
        for id in station.stopIDs {
            guard let stop = metadata.stops[id], stop.mode != .bus, let name = metadata.routes[stop.serviceID]?.localizedName,
                  !names.contains(name) else { continue }
            names.append(name)
        }
        return names.joined(separator: " · ")
    }
    func metroFrequencyLabel(_ headway: BusHeadway) -> String {
        let lower = max(1, Int((headway.lowerSeconds / 60).rounded())), upper = max(lower, Int((headway.upperSeconds / 60).rounded()))
        return lower == upper ? AppText.text("每 %@ 分一班", lower) : AppText.text("每 %@–%@ 分一班", lower, upper)
    }
    enum MetroPositionSource: Equatable { case official, sightings, schedule, timetable(delay: Int?) }
    func metroPositionLabel(_ source: MetroPositionSource, detailed: Bool) -> String {
        switch source {
        case .official: return detailed ? AppText.text("官方列車訊號 · 位置為估計") : AppText.text("官方列車訊號")
        case .sightings: return detailed ? AppText.text("依進站紀錄推估 · 到站請確認站名") : AppText.text("依進站紀錄推估")
        case .timetable(let delay): return Self.trainNote(delay: delay)
        case .schedule: return detailed ? AppText.text("依站間車程估計 · 到站請確認站名") : AppText.text("依站間車程估計")
        }
    }
    func metroRemaining(_ ride: TransitRide, at date: Date) -> (seconds: Double, stops: [BusStop], source: MetroPositionSource) {
        if let run = ride.train {
            // The timetable says where the train is due, and TRA by how much it is late.
            let late = delay(of: run, at: date), due = date.addingTimeInterval(-Double(late ?? 0) * 60)
            let ahead = ride.stops.indices.dropFirst().filter { run.arrivals.indices.contains($0) && run.arrivals[$0] > due }.map { ride.stops[$0] }
            return (max(0, run.arrival.timeIntervalSince(due)), ahead, .timetable(delay: late))
        }
        let metro = metadata.metro
        if let train = metroTrain(selectedTrainID),
           metro.canServe(ride, patternID: train.patternID, direction: train.direction, destinationStationID: train.destinationStationID),
           let pattern = metro.pattern(train.patternID, direction: train.direction),
           let alight = pattern.stationIDs.firstIndex(of: ride.alighting.stationID),
           let state = train.state(network: metro, at: date), !state.holding {
            let seconds = MetroTrainTimeline.secondsUntil(alight, state: state, pattern: pattern) ?? 0
            // Standing at a platform, the next stop is the one after it.
            let upcoming = state.atPlatform ? state.previousIndex + 1 : state.nextIndex
            let stops: [BusStop]
            if pattern.stationIDs.indices.contains(upcoming), let next = ride.stops.firstIndex(where: { $0.stationID == pattern.stationIDs[upcoming] }) {
                stops = Array(ride.stops[max(1, next)...])
            } else {
                stops = upcoming <= alight ? Array(ride.stops.dropFirst()) : []
            }
            return (seconds, stops, train.isEstimated ? .sightings : .official)
        }
        let schedule = metroScheduleRemaining(ride, at: date)
        return (schedule.seconds, schedule.stops, .schedule)
    }
    private func metroScheduleRemaining(_ ride: TransitRide, at date: Date) -> (seconds: Double, stops: [BusStop]) {
        let elapsed = boardedAt.map { max(0, date.timeIntervalSince($0)) } ?? 0
        var reached = 0
        for index in ride.stops.indices.dropFirst() {
            let seconds = metadata.metro.ridingSeconds(routeID: ride.route.id, direction: ride.direction,
                from: ride.boarding.stationID, to: ride.stops[index].stationID) ?? .infinity
            if seconds <= elapsed { reached = index }
        }
        let remaining = Array(ride.stops.dropFirst(min(reached + 1, ride.stops.count)))
        let total = metadata.metro.ridingSeconds(routeID: ride.route.id, direction: ride.direction,
            from: ride.boarding.stationID, to: ride.alighting.stationID) ?? 0
        return (max(0,total - elapsed), remaining)
    }
    func metroStopLabel(_ ride: TransitRide, stop: BusStop, at date: Date) -> String {
        if let run = ride.train {
            return ride.stops.firstIndex { $0.id == stop.id }.flatMap { run.arrivals.indices.contains($0) ? RailClock.label(run.arrivals[$0].addingTimeInterval(Double(delay(of: run, at: date) ?? 0) * 60), now: date) : nil } ?? ""
        }
        let remaining = metroRemaining(ride, at: date)
        let after = metadata.metro.ridingSeconds(routeID: ride.route.id, direction: ride.direction,
            from: stop.stationID, to: ride.alighting.stationID) ?? 0
        return AppText.text("約 %@ 分", max(0, Int(ceil(max(0, remaining.seconds - after) / 60))))
    }

    /// Boarding is confirmed by the rider. A delayed GPS fix must not put the
    /// boarding platform back into the remaining stops or continue past alighting.
    func onboardStops(for ride: TransitRide, at date: Date) -> [BusStop] {
        let planned = Array(ride.stops.dropFirst())
        var passedIDs = passedOnboardStops.flatMap { $0.rideID == ride.id ? $0.ids : nil } ?? []
        if let progress = onboardProgress, progress.rideID == ride.id, progress.hasConfirmedProgress {
            passedIDs.formUnion(progress.passedStopIDs)
        }
        if let bus = onboardVehicle(for: ride), bus.hasReliablePosition(at: date),
              let journey = metadata.journey(routeID: bus.routeID, direction: bus.direction),
              journey.progress(stopID: ride.alighting.id, vehicle: bus, at: date) != nil {
            for stop in planned where journey.progress(stopID: stop.id, vehicle: bus, at: date).map({ $0.distance < -20 }) == true {
                passedIDs.insert(stop.id)
            }
        }
        passedOnboardStops = (ride.id,passedIDs)
        // Keep unmapped intermediate platforms in the list until a later known
        // platform is passed. Missing geometry must not silently remove a stop.
        let passed = planned.indices.filter { passedIDs.contains(planned[$0].id) }
        return planned.dropFirst((passed.max() ?? -1) + 1).filter { !$0.isMarker }
    }
    func onboardTimeLabel(_ bus: BusVehicle, ride: TransitRide, stopID: String, at date: Date) -> String {
        let display = arrivalDisplay(bus, stopID: stopID, at: date, onboard: true)
        guard let index = onboardStops(for: ride, at: date).firstIndex(where: { $0.id == stopID }) else { return display.label }
        let count = AppText.remainingStops(index + 1)
        return count + " · " + onboardEstimateLabel(bus, stopID: stopID, at: date)
    }
    func onboardEstimateLabel(_ bus: BusVehicle, stopID: String, at date: Date) -> String {
        let display = arrivalDisplay(bus, stopID: stopID, at: date, onboard: true)
        return display.prediction != nil ? display.label : display.positionLabel
    }

    func onboardStopTimeLabel(_ ride: TransitRide, stopID: String, at date: Date) -> String {
        let seconds: Double
        if stopID == ride.alighting.id { seconds = busRemaining(ride,at:date).seconds }
        else if let progress = onboardProgress, progress.rideID == ride.id, progress.hasConfirmedProgress {
            seconds = arrivalForecast.ridingEstimate(ride,metadata:metadata,at:date,progress:progress,to:stopID,estimates:snapshot.estimates).seconds
        } else if let bus = onboardVehicle(for:ride),
                  let prediction = arrivalForecast.prediction(bus,stopID:stopID,metadata:metadata,at:date,allowTypicalWhenStopped:true) {
            seconds = prediction.seconds
        } else {
            seconds = max(60,arrivalForecast.ridingEstimate(ride,metadata:metadata,at:date,to:stopID,estimates:snapshot.estimates).seconds - max(0,date.timeIntervalSince(boardedAt ?? date)))
        }
        return AppText.text("約 %@ 分",max(1,Int(ceil(seconds/60))))
    }
    func onboardPositionSource(_ ride: TransitRide, at date: Date) -> String {
        if let progress = onboardProgress, progress.rideID == ride.id, progress.isFresh(at:date), progress.source == .phone {
            return AppText.text("依你的定位即時更新")
        }
        if onboardVehicle(for:ride)?.hasReliablePosition(at:date) == true {
            return AppText.text("依 GPS 位置與沿線車程估算")
        }
        return AppText.text("依站間車程估計 · 到站請確認站名")
    }

    func returnToWaiting() {
        alightReminder.reset()
        boardedVehicle = nil; planner.returnToWaiting()
        boardedAt = nil; anchorBoardedVehicle()
    }
    func alight() { clearJourneySuggestion(); alternativeCheckedAt = .distantPast; alightReminder.reset(); boardedVehicle = nil; boardedAt = nil; following = false; planner.advance(); anchorBoardedVehicle() }
    /// What a physical phone actually holds when the island looks wrong: how many of this
    /// app's activities iOS still lists, and whether background location asked for the indicator.
    func recordIslandDiagnostics(_ moment: String) {
        // Scene changes while browsing are not island events; keep the short log for trips.
        guard moment == "end" || planner.started || rideActivity.nativeCount > 0 else { return }
        JourneyDiagnostics.shared.record("island \(moment) trip=\(planner.started && !planner.arrived) \(rideActivity.nativeSummary)"
            + " state=\(rideActivity.debugState) bg_location=\(location.backgroundNavigation)")
    }
    func finishJourney() {
        defer { recordIslandDiagnostics("end") }
        let travelling = planner.started
        clearJourneySuggestion(); alternativeCheckedAt = .distantPast; alightReminder.reset(); boardedVehicle = nil; boardedAt = nil; selectedTrainID = nil; followingTrain = false; planner.finish(); tripPreference = nil; applyPersonalPreferences(); clearSelection(); anchorBoardedVehicle(); rideActivity.endAll()
        // After a trip the home screen's nearby stops describe where the rider is now, so the map
        // returns there too instead of staying on the trip's last view.
        if travelling, location.usableCoordinate != nil { focusMap(.userLocation) }
    }

    /// Keep the boarding card visible while following the specific physical vehicle the user chose.
    func trackApproachingVehicle(_ vehicle: BusVehicle, userInitiated: Bool = true) {
        routeOverviewReturn = nil; routeBoardingStopID = nil
#if DEBUG
        debugActions.append("track:" + vehicle.plate)
        TouchLog.action("track")
#endif
        walkingMapIndex = nil
        selectedVehicleID = vehicle.id; selectedRouteID = vehicle.routeID; allRouteVariants = false
        selectedStationID = nil; direction = vehicle.direction
        following = userInitiated ? beginFollowing(vehicle.id) : hasProAccess
        focusMap(.vehicle(vehicle.id))
        // Only a tap is answered with a tick: confirming boarding has its own, and restoring the map has none.
        if userInitiated { Haptics.selection() }
    }
    func routes(query: String) -> [RouteSearchResult] {
        var seen = Set<String>()
        let terms = [query] + (vocabulary.placeQueries(StationSearch.cleanQuery(query)) ?? [])
        return terms.flatMap { metadata.routeCatalog.search($0) }.filter { seen.insert($0.id).inserted }
    }
    var browsingRoutes: [RouteSearchResult] {
        let results = routes(query: query)
        guard query.isEmpty else { return results }
        let recent = recentRouteIDs.compactMap { id in results.first { $0.id == id } }
        return recent + results.filter { !recentRouteIDs.contains($0.id) }
    }
    var upcomingStops: [StopProgress] {
        guard let vehicle = selectedVehicle else { return [] }
        return metadata.journey(routeID: vehicle.routeID, direction: vehicle.direction)?.upcoming(vehicle: vehicle, at: Date()).filter { !$0.stop.isMarker } ?? []
    }
    func switchDirection() {
        guard let route = selectedRoute, let next = routeDirections.first(where: { $0 != direction }) else { return }
        selectRoute(route, direction: next, variantOnly: !allRouteVariants)
    }
    func oppositeStations(to station: Station) -> [Station] {
        metadata.stations.values.filter {
            $0.id != station.id && $0.name == station.name && $0.bearing != station.bearing &&
            $0.coordinate.distance(to: station.coordinate) < 250
        }.sorted { $0.coordinate.distance(to: station.coordinate) < $1.coordinate.distance(to: station.coordinate) }
    }
    func routeVehicles() -> [BusVehicle] {
        guard let id = selectedRouteID else { return [] }
        if let ride = planner.activeRide, metadata.routeIDs(serving: ride).contains(id), direction == ride.direction {
            return BoardingGuide.vehicles(ride: ride, metadata: metadata, snapshot: snapshot, at: Date(), approachingOnly: false).map(\.vehicle)
        }
        return metadata.vehicles(routeID: id, direction: direction, allVariants: allRouteVariants, in: snapshot.vehicles)
    }
}

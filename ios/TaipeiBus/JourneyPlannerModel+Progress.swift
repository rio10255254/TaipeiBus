import SwiftUI
import MapKit
import TransitCore

// The trip once it has begun: walking, in a car, waiting, aboard, a train that was missed.
extension JourneyPlannerModel {
    /// The driven leg under way, from calling the car until getting out of it.
    var carLeg: Int? {
        guard started, case .walk(let index) = currentStep, leftCar != index, selected?.walks.indices.contains(index) == true,
              selected?.walks[index].drives == true else { return nil }
        return index
    }
    /// A car was asked for in another app: the trip is under way when the rider comes back.
    func calledCar(_ option: JourneyOption, index: Int) {
        if !started, index == 0, scheduledDeparture == nil, !startsElsewhere() {
            select(option); begin()
            if started { onCarStarted?(index) }
        }
        guard selectedID == option.id, carLeg == index, carRide == .notCalled else { return }
        defer { onNavigationChange?() }
        carRide = .called; mapRevision += 1
    }
    func boardCar() {
        guard let index = carLeg, carRide != .aboard, let slot = options.firstIndex(where: { $0.id == selectedID }) else { return }
        defer { onNavigationChange?() }
        let leg = options[slot].walks[index]
        plannedDrive = (index, leg)
        // Nobody waits for it any longer.
        options[slot].walks[index].duration = max(0, (leg.duration ?? 0) - leg.hailSeconds)
        options[slot].walks[index].hailSeconds = 0
        carRide = .aboard; mapRevision += 1
        Haptics.stage()
    }
    /// Out of the car: at the destination, or at the station with the train still to board.
    func leaveCar() {
        guard let index = carLeg, let option = selected else { return }
        guard option.rides.indices.contains(index) else { endDriving(); advance(); return }
        guard let slot = options.firstIndex(where: { $0.id == option.id }) else { return }
        defer { onNavigationChange?() }
        let leg = options[slot].walks[index]
        if plannedDrive?.index != index { plannedDrive = (index, leg) }
        options[slot].walks[index].duration = leg.stationAllowance
        options[slot].walks[index].streetDuration = 0; options[slot].walks[index].hailSeconds = 0; options[slot].walks[index].distance = 0
        endDriving(); leftCar = index; mapRevision += 1
        Haptics.stage()
    }
    /// 「已上車」 or 「已下車」 pressed too soon.
    var canUndoCar: Bool { carLeg != nil && carRide == .aboard || leftCar != nil && currentStep == leftCar.map(JourneyStep.walk) }
    func undoCar() {
        guard canUndoCar, let planned = plannedDrive, let slot = options.firstIndex(where: { $0.id == selectedID }),
              options[slot].walks.indices.contains(planned.index) else { return }
        defer { onNavigationChange?() }
        let left = leftCar != nil
        options[slot].walks[planned.index] = planned.leg
        leftCar = nil; drivingProgress = nil; carRide = .called; mapRevision += 1
        if left { boardCar() } else { Haptics.selection() }
    }
    private func endDriving() {
        if drivingProgress != nil { drivingProgress = nil }
        if carRide != .notCalled { carRide = .notCalled }
        // A new road still being asked for belongs to the ride that has ended.
        if lastDrivingRequestAt != .distantPast {
            walkingTask?.cancel(); walkingTask = nil; walkingRequest?.cancel(); walkingRequest = nil
            walkingGeneration = UUID(); walkingRecalculating = false; lastDrivingRequestAt = .distantPast
        }
    }
    private func forgetCar() { endDriving(); leftCar = nil; plannedDrive = nil }

    private func updateDriving(index: Int, leg: WalkingLeg, coordinate: Coordinate, accuracy: Double, timestamp: Date, now: Date) {
        guard carLeg == index else { return }
        if walkingLegIndex != nil { endWalkingGuidance() }
        var progress = drivingProgress ?? DrivingProgress(coordinates: leg.coordinates.isEmpty ? [leg.from, leg.to] : leg.coordinates,
                                                          distance: leg.distance ?? leg.from.distance(to: leg.to) * 1.35, seconds: leg.drivingSeconds)
        guard progress.update(coordinate: coordinate, accuracy: accuracy, timestamp: timestamp, now: now) else { return }
        // Moving at a car's pace before 「已上車」 was pressed: the phone was in a pocket.
        let gotIn = progress.travelling && carRide != .aboard
        drivingProgress = progress; walkingRevision += 1
        if gotIn { boardCar() }
        guard carRide == .aboard else { return }
        // At the station's door the next thing is the train. At the destination the rider ends the trip.
        if progress.travelling, let straight = progress.straightDistance, straight <= 60, selected?.rides.indices.contains(index) == true { leaveCar(); return }
        guard progress.needsReroute(at: now), !walkingRecalculating, now.timeIntervalSince(lastDrivingRequestAt) >= 45 else { return }
        lastDrivingRequestAt = now; walkingRecalculating = true
        let token = walkingGeneration, optionID = selectedID
        walkingTask = Task { [weak self] in
            guard let self else { return }
            let road = try? await walk(WalkingLeg(from: coordinate, to: leg.to), guidance: true, transport: .automobile)
            guard !Task.isCancelled, walkingGeneration == token else { return }
            walkingRecalculating = false
            guard let road, road.verified, selectedID == optionID, carLeg == index, carRide == .aboard,
                  let slot = options.firstIndex(where: { $0.id == optionID }) else { return }
            let allowance = options[slot].walks[index].stationAllowance
            options[slot].walks[index].coordinates = road.coordinates; options[slot].walks[index].road = road.road
            options[slot].walks[index].distance = road.distance; options[slot].walks[index].streetDuration = road.duration
            options[slot].walks[index].duration = (road.duration ?? 0) + allowance
            var renewed = DrivingProgress(coordinates: road.coordinates, distance: road.distance ?? 0, seconds: road.duration ?? 0)
            if let fix = lastDrivingFix { renewed.update(coordinate: fix.coordinate, accuracy: fix.accuracy, timestamp: fix.timestamp, now: Date()) }
            drivingProgress = renewed; walkingRevision += 1; walkingRouteRevision += 1
        }
    }
    /// What is left of the drive under way, once the phone's position tells it.
    func remainingDrive(at index: Int) -> Double? {
        guard carLeg == index, carRide == .aboard, let drivingProgress, drivingProgress.hasPosition else { return nil }
        return drivingProgress.remainingSeconds
    }

    func endWalkingGuidance() {
        walkingTask?.cancel(); walkingTask = nil; walkingRequest?.cancel(); walkingRequest = nil
        walkingGeneration = UUID(); walkingLegIndex = nil; walkingProgress = nil
        walkingRecalculating = false; walkingRouteUnavailable = false; lastWalkingRequestAt = .distantPast
        walkingRevision += 1
    }

    func updateWalking(index: Int, coordinate: Coordinate, accuracy: Double, timestamp: Date, now: Date) {
        guard let option = selected, option.walks.indices.contains(index) else { return }
        let leg = option.walks[index]
        guard !leg.internalTransfer else { return }
        if leg.drives {
            lastDrivingFix = (coordinate, accuracy, timestamp)
            updateDriving(index: index, leg: leg, coordinate: coordinate, accuracy: accuracy, timestamp: timestamp, now: now); return
        }
        let first = walkingLegIndex != index
        if first {
            endWalkingGuidance(); walkingLegIndex = index
            walkingProgress = WalkingProgress(coordinates: leg.coordinates, distance: leg.distance ?? 0,
                seconds: leg.streetDuration ?? leg.duration ?? 0, learnsWalkingPace: leg.bike == nil)
        }
        guard var progress = walkingProgress else { return }
        let firstReliable = progress.lastFix == nil
        let advanced = progress.update(coordinate: coordinate, accuracy: accuracy, timestamp: timestamp, now: now)
        walkingProgress = progress
        if advanced { walkingRouteUnavailable = false; walkingRevision += 1 }
        // A cycling leg is three pieces of route, not one walk: rerouting it from here would
        // quietly turn the ride into a long walk. Its progress still updates.
        guard leg.bike == nil else { return }
        let fresh = accuracy >= 0 && accuracy <= 35 && abs(now.timeIntervalSince(timestamp)) <= 15
        let startChanged = (first || firstReliable) && coordinate.distance(to: leg.from) > 35 && progress.match == nil
        guard !insideStation(index: index, at: coordinate) else { return }
        guard fresh, (startChanged || progress.needsReroute), !walkingRecalculating,
              now.timeIntervalSince(lastWalkingRequestAt) >= 20 else { return }
        walkingRecalculating = true; walkingRouteUnavailable = false; lastWalkingRequestAt = now
        let token = walkingGeneration, optionID = option.id
        walkingTask = Task { [weak self] in
            guard let self else { return }
            do {
                var refreshed = try await walk(WalkingLeg(from: coordinate, to: leg.to), guidance: true)
                guard !Task.isCancelled, walkingGeneration == token, selectedID == optionID,
                      walkingLegIndex == index, let slot = options.firstIndex(where: { $0.id == optionID }) else { return }
                walkingRecalculating = false
                guard refreshed.verified else { walkingRouteUnavailable = true; return }
                refreshed.streetDuration = refreshed.duration
                // Out on the street by now: the exit is behind the rider, and its sign would point the wrong way.
                let left = leg.stationAccess?.named == true && leg.stationAccess?.entering == false
                refreshed.stationSeconds = left ? 0 : leg.stationSeconds; refreshed.stationAccess = left ? nil : leg.stationAccess
                let stationAllowance = left ? 0 : max(0,(leg.duration ?? 0) - (leg.streetDuration ?? leg.duration ?? 0))
                refreshed.duration = (refreshed.duration ?? 0) + stationAllowance
                options[slot].walks[index] = refreshed
                walkingProgress = WalkingProgress(coordinates: refreshed.coordinates, distance: refreshed.distance ?? 0, seconds: refreshed.streetDuration ?? refreshed.duration ?? 0)
                walkingRevision += 1; walkingRouteRevision += 1
            } catch {
                if walkingGeneration == token, !Task.isCancelled { walkingRecalculating = false; walkingRouteUnavailable = true }
            }
        }
    }

    /// Just off the train and not yet out by the planned exit: the walk keeps starting there.
    func insideStation(index: Int, at coordinate: Coordinate) -> Bool {
        guard started, let option = selected, option.walks.indices.contains(index), option.rides.indices.contains(index - 1),
              let access = option.walks[index].stationAccess, access.named, !access.entering,
              // Once on the walk itself, it is an ordinary walk again.
              walkingLegIndex != index || walkingProgress?.hasConfirmedProgress != true else { return false }
        return StationExitWalk.stillInside(rider: coordinate, exit: option.walks[index].from,
                                           station: option.rides[index - 1].alighting.coordinate)
    }

    /// Which part of a cycling leg the rider is in now, from how far along the leg they are.
    func cyclingPhase(at index: Int) -> BikeLeg.Phase? {
        guard let option = selected, option.walks.indices.contains(index), let bike = option.walks[index].bike else { return nil }
        guard walkingLegIndex == index, let progress = walkingProgress, progress.hasConfirmedProgress else { return .toPickup }
        return bike.phase(remainingMeters: progress.remainingDistance)
    }
    /// What to do right now on a cycling leg: fetch the bike, ride it, or walk on after docking.
    func cyclingInstruction(at index: Int) -> String? {
        guard let option = selected, option.walks.indices.contains(index), let bike = option.walks[index].bike,
              let phase = cyclingPhase(at: index) else { return nil }
        switch phase {
        case .toPickup: return AppText.text("走到 %@ 借 YouBike", bike.pickup.localizedName)
        case .riding: return AppText.text("騎到 %@ 還車", bike.dropoff.localizedName)
        case .fromDropoff:
            let target = option.rides.indices.contains(index) ? option.rides[index].boarding.localizedName
                : destination?.localizedName ?? AppText.text("目的地")
            return AppText.text("已還車，步行到 %@", target)
        }
    }
    func walkingCoordinates(at index: Int) -> [Coordinate] {
        if leftCar == index, started { return [] }
        if carLeg == index, carRide == .aboard, let drivingProgress { return drivingProgress.remainingCoordinates }
        if walkingLegIndex == index, let walkingProgress { return walkingProgress.remainingCoordinates }
        return selected?.walks.indices.contains(index) == true ? selected!.walks[index].coordinates : []
    }

    /// The turn the rider walks towards now, and how far it still is; nil while the place on the walk is
    /// unknown and once only the arrival is left.
    var nextWalkingTurn: (turn: WalkingTurn, meters: Double)? {
        guard started, !walkingRecalculating, case .walk(let index) = currentStep, walkingLegIndex == index,
              let walks = selected?.walks, walks.indices.contains(index), walks[index].bike == nil, !walks[index].drives,
              let progress = walkingProgress, progress.hasConfirmedProgress, let along = progress.match?.along,
              progress.line.length > 0, let turn = WalkingTurn.next(walks[index].turns, after: along) else { return nil }
        return (turn, (turn.along - along) * progress.routeDistance / progress.line.length)
    }
    /// Still well short of the end of this walk, so walking on is the next thing to do. False once there, or
    /// while the place on the walk is unknown.
    func stillWalking(at index: Int) -> Bool {
        guard walkingLegIndex == index, let progress = walkingProgress, progress.hasConfirmedProgress else { return false }
        return progress.remainingDistance > 80
    }
    /// Whether walking is the next thing to do. Until the phone has found the rider on a real walk, for as long as it
    /// takes: 「已上車」 stood out the moment they set off.
    func walksNext(at index: Int, date: Date) -> Bool {
        guard walkingLegIndex != index || walkingProgress?.confirmedAt == nil else { return stillWalking(at: index) }
        guard started, currentStep == .walk(index), let leg = selected?.walks[index], !leg.drives, !leg.internalTransfer else { return false }
        return (leg.distance ?? 0) > 150 && date.timeIntervalSince(stepBegan) < leg.duration ?? 0
    }

    /// The same for the walk to the destination. Before the first place on it is known, nobody has arrived
    /// at the end of a long walk either.
    func stillWalkingToDestination(at index: Int) -> Bool {
        guard walkingLegIndex == index, walkingProgress?.hasConfirmedProgress == true else {
            return started && selected?.walks.indices.contains(index) == true && (selected?.walks[index].distance ?? 0) > 150
        }
        return stillWalking(at: index)
    }

    /// Seconds until a rider on the way to a station can board there. Until the phone has found them on the walk, as planned
    /// less what has passed since; 「進站中」 stood above a walk of half an hour. Nil at the station, where no position
    /// says how far the platform is, and when their last place is an old one.
    func secondsToPlatform(at index: Int, date: Date) -> Double? {
        guard started, currentStep == .walk(index), let leg = selected?.walks[index], !leg.drives, !leg.internalTransfer,
              (leg.distance ?? 0) > 80, let planned = leg.duration else { return nil }
        guard walkingLegIndex == index, let progress = walkingProgress, let seen = progress.confirmedAt else {
            let left = planned - max(0, date.timeIntervalSince(stepBegan))
            return left > 0 ? left : nil
        }
        guard stillWalking(at: index), date.timeIntervalSince(seen) < 90 else { return nil }
        return (leg.bike.map { $0.remaining(meters: progress.remainingDistance).total } ?? progress.remainingSeconds) + leg.stationAllowance
    }
    /// Beside 「步行剩餘」 stands a walker, also on the way to the bicycle and away from it.
    func legSymbol(at index: Int) -> String {
        guard let option = selected, option.walks.indices.contains(index), option.walks[index].bike != nil else { return "figure.walk" }
        guard walkingLegIndex == index, walkingProgress?.hasConfirmedProgress == true else { return "bicycle" }
        return cyclingPhase(at: index) == .riding ? "bicycle" : "figure.walk"
    }
    /// `brief` leaves the minutes out, where the trip's own remaining time already stands above.
    func walkingStatus(at index: Int, brief: Bool = false) -> String? {
        if carLeg == index {
            guard carRide == .aboard, let drivingProgress, drivingProgress.hasPosition else { return nil }
            return drivingProgress.arriving ? AppText.text("就在附近") : AppText.text("還有 %@", distanceLabel(drivingProgress.remainingDistance))
        }
        guard walkingLegIndex == index else { return nil }
        if walkingRecalculating { return AppText.text("重新規劃步行中") }
        if walkingRouteUnavailable { return AppText.text("步行路線暫時無法更新") }
        guard let progress = walkingProgress, progress.hasConfirmedProgress else {
            // The way out comes first; until then there is no place on the walk to confirm.
            if let access = selected?.walks[index].stationAccess, access.named, !access.entering { return access.text }
            return AppText.text("正在確認步行位置")
        }
        if progress.remainingDistance < 12 { return AppText.text("就在附近") }
        if let option = selected, option.walks.indices.contains(index), let bike = option.walks[index].bike {
            if bike.phase(remainingMeters: progress.remainingDistance) == .riding {
                let meters = max(0, progress.remainingDistance - bike.fromDropoffMeters)
                let seconds = bike.rideSeconds * min(1, meters / max(1, bike.rideMeters))
                return AppText.text("騎乘剩餘 %@ · %@ 分", distanceLabel(meters), max(1, Int(ceil(seconds / 60))))
            }
            let remaining = bike.remaining(meters: progress.remainingDistance)
            let meters = bike.phase(remainingMeters: progress.remainingDistance) == .toPickup
                ? max(0, progress.remainingDistance - bike.rideMeters - bike.fromDropoffMeters) : progress.remainingDistance
            let seconds = bike.phase(remainingMeters: progress.remainingDistance) == .toPickup
                ? max(0, remaining.total - remaining.cycling - bike.fromDropoffSeconds) : remaining.total
            return AppText.text("步行剩餘 %@ · %@ 分", distanceLabel(meters), max(1, Int(ceil(seconds / 60))))
        }
        if let leg = selected?.walks[index], leg.offPathEnd > 0, progress.remainingDistance <= leg.offPathEnd {
            return AppText.text("還有 %@ · 地圖上沒有路", distanceLabel(progress.remainingDistance))
        }
        if brief { return AppText.text("還有 %@", distanceLabel(WalkingTurn.shownMeters(progress.remainingDistance))) }
        // The steps count the way down to the platform; so does this, and says so.
        if let option = selected, option.rides.indices.contains(index), ![.bus, .ferry].contains(option.rides[index].route.mode),
           index == 0 || option.rides[index - 1].route.mode == .bus, case let inside = option.walks[index].stationAllowance, inside >= 30 {
            return AppText.text("還有 %@ · %@ 分到月台", distanceLabel(progress.remainingDistance), max(1, Int(ceil((progress.remainingSeconds + inside) / 60))))
        }
        return AppText.text("步行剩餘 %@ · %@ 分", distanceLabel(progress.remainingDistance), max(1, Int(ceil(progress.remainingSeconds / 60))))
    }

    /// The exit sign to follow on the walk to the next vehicle: into its station, or out of the last one.
    var boardingAccess: StationAccess? {
        guard case .walk(let index) = currentStep, let option = selected, option.rides.indices.contains(index),
              option.walks.indices.contains(index), option.walks[index].bike == nil,
              let access = option.walks[index].stationAccess, access.named else { return nil }
        return access
    }
    /// The access walk and train-platform directions share the existing map;
    /// boarding still happens only after the rider explicitly confirms it.
    func accessInstruction(at index: Int, date: Date) -> String? {
        guard started, currentStep == .walk(index), let option = selected,
              option.walks.indices.contains(index), option.rides.indices.contains(index) else { return nil }
        let leg = option.walks[index], ride = option.rides[index]
        if leg.bike != nil { return cyclingInstruction(at: index) }
        if leftCar == index { return ride.route.mode == .bus ? nil : leg.stationInstruction ?? AppText.text("前往 %@ 月台", ride.route.localizedName) }
        if leg.internalTransfer { return leg.stationInstruction ?? AppText.text("前往 %@ 月台", ride.route.localizedName) }
        if (leg.distance ?? .infinity) <= 30, (leg.streetDuration ?? leg.duration ?? .infinity) <= 45 {
            return ride.route.mode == .bus ? nil : leg.stationInstruction
        }
        if walkingLegIndex == index, let progress = walkingProgress, progress.hasConfirmedProgress,
           progress.remainingDistance <= 30 {
            if ride.route.mode != .bus, ride.route.mode != .ferry { return leg.stationInstruction ?? AppText.text("前往 %@ 月台", ride.route.localizedName) }
            return nil
        }
        return AppText.text(leg.drives ? "前往 %@" : "步行至 %@", ride.boarding.localizedName)
    }
    func canUse(_ option: JourneyOption) -> Bool {
        guard option.verified, option.walkIssue == nil, unavailableBoarding(option) == nil else { return false }
        return option.walks.compactMap(\.bike).allSatisfy {
            BikeRouting.confirmed($0.pickup, availability: bikeAvailability, renting: true, minimum: 1) &&
            BikeRouting.confirmed($0.dropoff, availability: bikeAvailability, renting: false, minimum: 1)
        }
    }
    func canContinueSelected() -> Bool {
        guard let option = selected, started, let step = currentStep else { return false }
        let first: Int
        switch step { case .walk(let i): first = i; case .ride(let i): first = i + 1 }
        for ride in option.rides.dropFirst(first) {
            if let status = latestSnapshot.estimates.value(routeID: ride.route.parentID, stopID: ride.boarding.id, at: Date()),
               [-2, -3, -4].contains(status) { return false }
        }
        for (index, leg) in option.walks.enumerated() where index >= first {
            guard let bike = leg.bike else { continue }
            let phase = index == first ? cyclingPhase(at: index) : .toPickup
            if phase == .fromDropoff { continue }
            if phase != .riding && !BikeRouting.confirmed(bike.pickup, availability: bikeAvailability, renting: true, minimum: 1) { return false }
            if !BikeRouting.confirmed(bike.dropoff, availability: bikeAvailability, renting: false, minimum: 1) { return false }
        }
        return true
    }
    func preferenceScore(_ option: JourneyOption, at date: Date) -> Double {
        guard let timing = duration(option, at: date) else { return .infinity }
        return JourneyPreferenceCost.score(elapsed: timing.totalSeconds,
            walking: timing.onFootSeconds, waiting: timing.waitingOnTheWay,
            transfers: max(0, option.rides.count - 1), rentals: option.walks.filter { $0.bike != nil }.count,
            unknownWaits: timing.unknownWaits, supplyRisk: supplyRisk(option, at: date), preferences: preferences) + option.expense(at: clock(date))
    }
    func begin() {
        guard scheduledDeparture == nil, let option = selected, canUse(option) else { return }
        defer { onNavigationChange?() }
        cancelRequests(); forgetCar()
        started = true; stepIndex = 0; mapRevision += 1
        Haptics.stage()
    }
    /// A separate planner may evaluate the remaining journey without changing the active
    /// planner's selection, map, walking progress or boarded vehicle.
    func resolveRemaining(metadata: TransitMetadata, from start: TravelPlace, to end: TravelPlace,
                          settings: LiveSettings, snapshot: TransitSnapshot, forecast: VehicleArrivalForecast,
                          bikes: BikeNetwork, availability: BikeAvailability?, cacheFrom: JourneyPlannerModel,
                          maximumWait: Double = 18) async -> JourneyOption? {
        cancelRequests(); origin = start; destination = end; usingLocation = false
        preferences = settings.planning; receivedSnapshot = snapshot; self.forecast = forecast; departuresCache.removeAll(keepingCapacity: true)
        bikeNetwork = bikes; bikeAvailability = availability
        walkingCache.merge(cacheFrom.walkingCache) { a, b in a.date > b.date ? a : b }
        evaluatingRemainingJourney = true
        plan(metadata: metadata)
        defer { cancelRequests(); evaluatingRemainingJourney = false }
        let began = ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled {
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            if let selected, canUse(selected), (!planning && !checkingWalks || elapsed >= 8) { return selected }
            if elapsed >= maximumWait { return selected.flatMap { canUse($0) ? $0 : nil } }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return nil }
        }
        return nil
    }
    @discardableResult
    func adoptRemaining(_ option: JourneyOption, from start: TravelPlace) -> Bool {
        defer { onNavigationChange?() }
        guard started, case .walk = currentStep, canUse(option),
              option.walks.count == option.rides.count + 1 else { return false }
        if case .walk(let index) = currentStep, selected?.walks.indices.contains(index) == true,
           selected?.walks[index].bike != nil {
            guard walkingLegIndex == index, let progress = walkingProgress, progress.locationConfirmed,
                  let fix = progress.lastFix, Date().timeIntervalSince(fix) < 20,
                  cyclingPhase(at: index) == .toPickup else { return false }
        }
        cancelRequests(); forgetCar(); origin = start; usingLocation = true
        verifiedPool = [option]; connectionBases = [:]; attemptedBikeConnections = []; stationRefinements = [:]
        options = [option]; selectedID = option.id; selectionConfirmed = true
        optionLabels = [:]; comparisonChanged = false; message = nil
        started = true; stepIndex = 0; mapRevision += 1
        return true
    }
    func advance() {
        guard started, stepIndex < steps.count else { return }
        defer { onNavigationChange?() }
        endDriving()
        stepIndex += 1; mapRevision += 1
        if arrived { Haptics.success() } else { Haptics.stage() }
    }
    func boardCurrentRide() {
        guard let index = boardingRideIndex,
              let target = steps.firstIndex(of: .ride(index)) else { return }
        defer { onNavigationChange?() }
        cancelRequests()
        started = true; stepIndex = target; mapRevision += 1
        Haptics.stage()
    }
    func returnToWaiting() {
        guard case .ride(let index) = currentStep,
              let target = steps.firstIndex(of: .walk(index)) else { return }
        defer { onNavigationChange?() }
        started = true; stepIndex = target; mapRevision += 1
        Haptics.selection()
    }
    func finish() {
        defer { onNavigationChange?() }
        cancelRequests(); forgetCar(); started = false; destination = nil; options = []; selectedID = nil; message = nil; stepIndex = 0; mapRevision += 1
        preferredMode = .any; scheduledDeparture = nil; arrivalDeadline = nil; constraints = TripConstraints(); constraintsUnmet = false
        verifiedPool = []; farWalks = [:]; connectionBases = [:]; attemptedBikeConnections = []; searchedBikeGateways = false; comparisonChanged = false; optionLabels = [:]
        integratedSearchHasSupply = false; lastIntegratedBikeSearch = .distantPast; lastIntegratedSupplyAt = .distantPast; stationRefinements = [:]
    }
    func openAppleTransit() {
        guard let destination else { return }
        let source = origin?.mapItem ?? MKMapItem.forCurrentLocation()
        MKMapItem.openMaps(with: [source, destination.mapItem], launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeTransit])
    }
    func unavailableBoarding(_ option: JourneyOption, at suppliedDate: Date = Date()) -> (route: String, status: Int)? {
        let date = clock(suppliedDate)
        // The last bus of tonight has gone; the way to a train tomorrow morning does not need it, nor does a trip
        // on the first metro.
        if heldSeconds(option, at: date) == 0, (duration(option, at: date)?.morningSeconds ?? 0) == 0 { for ride in option.rides {
            if let eta = latestSnapshot.estimates.value(routeID: ride.route.parentID, stopID: ride.boarding.id, at: date),
               [-2, -3, -4].contains(eta) { return (ride.route.localizedName, eta) }
        } }
        // Street verification may move the arrival at a platform past its last train.
        // Recheck every rail line at that platform's clock, rather than query time.
        if let metadata = lastMetadata {
            let estimates = ridingEstimates(option, at: date), riding = estimates.map(\.seconds)
            guard let trip = contextualTrip(option, at: date, riding: riding) else { return nil }
            if let missed = missedTrain(trip, option: option, riding: riding, at: date) { return (missed, Self.missedTrainStatus) }
            let timing = TripRanking.assessment(trip, estimates: latestSnapshot.estimates, at: date,
                preferences: preferences, walkingDurations: option.walks.map(\.duration),
                ridingDurations: riding, ridingSpreads: estimates.map(\.spreadSeconds))
            var cursor = timing.heldSeconds
            for index in trip.rides.indices {
                let ride = trip.rides[index]
                cursor += option.walks.indices.contains(index) ? option.walks[index].duration ?? trip.planningWalkSeconds[index] : trip.planningWalkSeconds[index]
                let ready = date.addingTimeInterval(cursor), wait = timing.waits[index].seconds
                cursor += wait
                // On the platform before the last train is in time, however long the typical wait. Before
                // the first train, waiting for it counts; waiting through the night does so only for a trip planned that way.
                func runs(_ time: Date) -> Bool {
                    metadata.metro.isOperating(routeID: ride.route.id, direction: ride.direction, from: ride.boarding.stationID, to: ride.alighting.stationID, at: time)
                }
                if ride.route.mode != .bus, timing.waits[index].evidence != .official,
                   metadata.metro.pattern(ride.route.id, direction: ride.direction) != nil,
                   !runs(ready), (wait > 5_400 && !(index == 0 && trip.forTheMorning)) || !runs(ready.addingTimeInterval(wait + 30)) {
                    return (ride.route.localizedName, -3)
                }
                cursor += riding[index]
            }
        }
        return nil
    }
    private func missedTrain(_ trip: TransitTrip, option: JourneyOption, riding: [Double], at date: Date) -> String? {
        guard trip.trainFamily != nil else { return nil }
        let timing = TripRanking.assessment(trip, estimates: latestSnapshot.estimates, at: date, preferences: preferences,
            walkingDurations: option.walks.map(\.duration), ridingDurations: riding,
            departures: boardingDepartures(trip.rides, at: date, held: heldSeconds(option, at: date, riding: riding)))
        var ready = timing.heldSeconds
        for (index, ride) in trip.rides.enumerated() {
            ready += option.walks.indices.contains(index) ? option.walks[index].duration ?? trip.planningWalkSeconds[index] : trip.planningWalkSeconds[index]
            if let departure = ride.train?.departure.timeIntervalSince(date), ready > departure + 30 { return ride.route.localizedName }
            ready += timing.waits[index].seconds + riding[index]
        }
        return nil
    }
    /// The same journey on another of its trains. The streets at both ends are already checked.
    private func onTrain(_ trip: TransitTrip, instead option: JourneyOption) -> JourneyOption? {
        guard let metadata = lastMetadata, let origin, let destination, let current = option.trip else { return nil }
        var next = trip; let first = trip.trainIndexes.first.flatMap { trip.rides[$0].train?.departure } ?? .distantPast
        // Every other train stays on offer, the one just left included, in the order they leave.
        var unused = current; unused.later = []
        func departure(_ trip: TransitTrip) -> Date { trip.trainIndexes.first.flatMap { trip.rides[$0].train?.departure } ?? .distantPast }
        next.later = (current.later.filter { $0.id != trip.id } + [unused]).sorted { departure($0) < departure($1) }
        var result = self.option(next, metadata: metadata, origin: origin, destination: destination)
        for index in result.walks.indices where !result.walks[index].internalTransfer {
            guard let known = option.walks.first(where: { $0.verified && !$0.internalTransfer && $0.drives == result.walks[index].drives &&
                ($0.stationSeconds == result.walks[index].stationSeconds) && $0.to.distance(to: result.walks[index].to) < 400 && $0.from.distance(to: result.walks[index].from) < 400 }) else { return nil }
            result.walks[index] = known
        }
        return first > .distantPast ? result : nil
    }
    /// 「搭下一班」: takes another train of the route on the card.
    func chooseTrain(_ trip: TransitTrip, for option: JourneyOption) {
        guard !started || boardingRideIndex != nil, let next = onTrain(trip, instead: option), canUse(next) else { return }
        defer { onNavigationChange?() }
        replace(option, with: next)
    }
    /// 「也可搭」: another bus from the same stop to the same stop, because it comes first. The streets on foot stay as they are.
    func chooseBus(_ ride: TransitRide, insteadOf current: TransitRide) {
        guard let option = selected, let trip = option.trip, let index = trip.rides.firstIndex(where: { $0.id == current.id }),
              !started || boardingRideIndex.map({ $0 <= index }) == true,
              let metadata = lastMetadata, let origin, let destination else { return }
        var rides = trip.rides; rides[index] = metadata.timed(ride, at: clock(.now))
        var next = self.option(trip.replacingRides(rides), metadata: metadata, origin: origin, destination: destination)
        guard next.walks.count == option.walks.count else { return }
        next.walks = option.walks; next.walkIssue = option.walkIssue
        defer { onNavigationChange?() }
        replace(option, with: next)
    }
    private func replace(_ option: JourneyOption, with next: JourneyOption) {
        verifiedPool.removeAll { $0.id == option.id || $0.id == next.id }; verifiedPool.append(next)
        options.removeAll { $0.id == next.id }
        if let index = options.firstIndex(where: { $0.id == option.id }) { options[index] = next }
        optionLabels[next.id] = optionLabels[option.id]; optionReasons[next.id] = optionReasons[option.id]
        if selectedID == option.id { selectedID = next.id; selectionConfirmed = true; selectionChosen = true }
        mapRevision += 1; Haptics.selection()
    }
    /// A train that can no longer be caught gives way to the next one, so the list never empties with the clock.
    func rollTrains(at date: Date) {
        for option in verifiedPool where option.trip?.later.isEmpty == false && unavailableBoarding(option, at: date)?.status == Self.missedTrainStatus {
            for trip in option.trip!.later {
                guard let next = onTrain(trip, instead: option), unavailableBoarding(next, at: date) == nil else { continue }
                verifiedPool.removeAll { $0.id == option.id }; verifiedPool.append(next)
                if let index = options.firstIndex(where: { $0.id == option.id }) { options[index] = next }
                if selectedID == option.id { selectedID = next.id; mapRevision += 1 }
                break
            }
        }
    }
}

import SwiftUI
import Combine
import UIKit
import TransitCore

// The Lock Screen, the widget and the alighting reminder: what follows a trip while the app is closed.
extension TransitAppModel {
    var alightReminderState: NavigationFeatureState { navigationReadiness.reminder(enabled: alightReminderOn) }
    var alightReminderActive: Bool { alightReminderState == .ready }
    var alightReminderStatus: String {
        switch alightReminderState {
        case .ready: return AppText.text("下車提醒已準備好")
        case .disabled: return AppText.text("下車提醒已關閉")
        case .needsPermission: return AppText.text("需要允許通知")
        case .checking: return AppText.text("確認通知設定中")
        case .requiresPro: return AppText.text("Pro 功能")
        case .unavailable: return AppText.text("提醒暫時無法開啟")
        }
    }
    var liveActivityStatus: String {
        switch liveActivityState {
        case .ready: return liveActivityRunning ? AppText.text("行程資訊顯示中") : AppText.text("開始導航後顯示")
        case .disabled: return AppText.text("即時動態已關閉")
        case .needsPermission: return AppText.text("需要允許即時動態")
        case .unavailable: return AppText.text("本次行程尚未顯示")
        case .checking: return AppText.text("確認設定中")
        case .requiresPro: return AppText.text("Pro 功能")
        }
    }
    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
    func requestAlightReminderAccess() {
        guard purchases.hasPro else { showingProPlans = true; return }
        if alightReminder.permission == .denied { openAppSettings(); return }
        Task { [weak self] in
            guard let self else { return }
            _ = await self.alightReminder.authorize()
            self.synchronizeNavigationState()
        }
    }
    func setAlightReminderPreference(_ enabled: Bool) {
        alightReminderOn = enabled
        if enabled, alightReminder.permission == .notDetermined { requestAlightReminderAccess() }
    }
    func retryLiveActivity() { rideActivity.allowRestart(); synchronizeNavigationState() }
    func refreshNavigationPermissions() async {
        await alightReminder.refreshPermission()
        synchronizeNavigationState()
    }
    /// Seconds until the rider reaches the alighting stop of the ride they are on.
    func onboardSecondsToAlight(_ ride: TransitRide, at date: Date) -> Double? {
        if ride.route.mode != .bus { return metroRemaining(ride, at: date).seconds }
        guard boardedAt != nil else { return nil }
        return busRemaining(ride, at: date).seconds
    }
    func updateAlightReminder() {
        guard alightReminderActive, boardedAt != nil, case .ride(let index) = planner.currentStep,
              let rides = planner.selected?.rides, rides.indices.contains(index) else { alightReminder.cancel(); return }
        let ride = rides[index], now = Date()
        guard let seconds = onboardSecondsToAlight(ride, at: now) else { return }
        alightReminder.update(rideID: ride.id, stopName: ride.alighting.localizedName, secondsToAlight: seconds, now: now)
    }
    /// The bell on the riding card: Pro turns the reminder on or off; otherwise it shows Pro.
    func toggleAlightReminder() {
        guard purchases.hasPro else { showingProPlans = true; return }
        if alightReminderActive { alightReminderOn = false; Haptics.toggle(false) }
        else { alightReminderOn = true; requestAlightReminderAccess(); Haptics.toggle(true) }
    }
    /// While a Pro trip is in progress the app keeps refreshing behind the Lock Screen, through
    /// iOS background navigation location, so the Live Activity's stops and countdown and the
    /// alighting reminder follow the real bus or train.
    var journeyInBackground: Bool {
        navigationReadiness.canRunInBackground(started: planner.started, arrived: planner.arrived,
            reminderEnabled: alightReminderOn, activityEnabled: rideActivityOn, activityRunning: rideActivity.isRunning)
    }
    var runsLiveWork: Bool { isActive || journeyInBackground }
    /// Starts/stops on the user's transition, independently of provider refresh or SwiftUI.
    func synchronizeNavigationState(publishLocation: Bool = false) {
#if DEBUG || ISLAND_RENDER_AUDIT
        if ProcessInfo.processInfo.arguments.contains("--preview-island") { return }
#endif
        guard !synchronizingNavigation else { return }
        synchronizingNavigation = true
        defer { synchronizingNavigation = false }
        if !planner.started { recordedCommuteStart = false }
        if planner.started, !recordedCommuteStart {
            recordedCommuteStart = true
            if let id = activeSavedJourneyID, let saved = commutes.journeys.first(where: { $0.id == id }),
               planner.destination?.coordinate == saved.destination.coordinate,
               saved.origin == nil || planner.origin?.coordinate == saved.origin?.coordinate {
                commuteHabits.record(id, available: Set(commutes.journeys.map(\.id)))
            }
        }
        let readiness = NavigationReadiness(hasPro: purchases.hasPro, checkingPro: purchases.checkingAccess,
            notifications: alightReminder.permission, location: location.navigationPermission,
            liveActivitiesAllowed: rideActivity.isAllowed)
        if readiness != navigationReadiness { navigationReadiness = readiness }
        updateWalkingLocation(); anchorBoardedVehicle(publish: publishLocation)
        if !planner.started || planner.arrived {
            if !planner.started { boardedAt = nil; boardedVehicle = nil }
            alightReminder.cancel(); rideActivity.endAll(recheckSystem: false)
            location.setBackgroundNavigation(false)
            location.setWalkingNavigation(stationWalk.isActive); location.setRidingNavigation(false)
        } else {
            rideActivity.update(rideActivityState(at: Date()), destination: planner.destination?.localizedName ?? "",
                                language: language, enabled: purchases.hasPro && rideActivityOn,
                                presentImportantUpdates: UIApplication.shared.applicationState == .background,
                                alightingAlerts: alightReminderActive)
            location.setBackgroundNavigation(journeyInBackground)
            updateAlightReminder()
        }
        navigationVoice.update()
        let activityState = navigationReadiness.liveActivity(enabled: rideActivityOn,
            failed: planner.started && ["unavailable", "dismissed"].contains(rideActivity.debugState))
        if liveActivityState != activityState { liveActivityState = activityState }
        if liveActivityRunning != rideActivity.isRunning { liveActivityRunning = rideActivity.isRunning }
#if DEBUG
        if rideActivityDebug != rideActivity.debugState { rideActivityDebug = rideActivity.debugState }
#endif
    }
    func updateLiveSurfaces() {
        synchronizeNavigationState()
        commuteHabits.prune(available: Set(commutes.journeys.map(\.id)))
        // Until StoreKit answers, leave both as they are rather than ending a subscriber's trip.
        guard !purchases.checkingAccess else { return }
        let now = Date()
        openPendingSavedJourney(); departures.expire(at: now)
        recordSavedJourneyRide()
        let proUntil = purchases.hasPro ? purchases.periodEndsAt ?? now.addingTimeInterval(3 * 86_400) : nil
        commuteWidget.publish(commuteWidget.payload(commutes.journeys, proUntil: proUntil, language: language, now: now))
        planSavedJourneyForWidget()
    }
    private func widgetRide(_ ride: TransitRide, walkSeconds: Double) -> CommuteWidgetPayload.Ride {
        // A bus without live times says how often it runs, as the metro does.
        let headway = ride.route.mode != .bus ? metroHeadway(ride, at: Date())?.midpoint
            : metadata.isTimetabled(ride.route) ? ride.route.servicePlans[ride.direction]?.service(at: Date()).headway?.midpoint : nil
        return CommuteWidgetBridge.ride(ride, walkSeconds: walkSeconds, headwaySeconds: headway)
    }
    private func recordSavedJourneyRide() {
        guard let id = activeSavedJourneyID else { return }
        guard let saved = commutes.journeys.first(where: { $0.id == id }),
              planner.destination?.coordinate == saved.destination.coordinate else { activeSavedJourneyID = nil; return }
        guard let option = planner.selected else { return }
        let from = saved.origin?.coordinate ?? planner.origin?.coordinate
        guard let ride = option.rides.first else { commuteWidget.record(id, ride: nil, from: from); return }
        commuteWidget.record(id, ride: widgetRide(ride, walkSeconds: option.walks.first?.duration ?? option.trip?.planningWalkSeconds.first ?? 0), from: from)
    }
    /// One saved trip at a time, in the background, so the widget knows each trip's bus without
    /// the rider opening every trip first.
    private func planSavedJourneyForWidget() {
        guard purchases.hasPro, !widgetPlanning, !planner.planning, !metadata.routes.isEmpty,
              let journey = commuteWidget.needsPlanning(commutes.journeys, location: location.usableCoordinate, now: Date()) else { return }
        commuteWidget.markPlanned(journey.id)
        guard let from = journey.origin?.coordinate ?? location.usableCoordinate else { return }
        widgetPlanning = true
        let metadata = self.metadata, preferences = journey.preference.applying(to: liveSettings.planning)
        Task { [weak self] in
            guard let self else { return }
            let result = await self.planner.firstRide(metadata: metadata, from: from, to: journey.destination.coordinate, preferences: preferences)
            self.widgetPlanning = false
            switch result {
            case .ride(let ride, let walk)?: self.commuteWidget.record(journey.id, ride: self.widgetRide(ride, walkSeconds: walk), from: from)
            case .walk?: self.commuteWidget.record(journey.id, ride: nil, from: from)
            case nil: break
            }
        }
    }
    func rideActivityState(at now: Date) -> RideActivityAttributes.ContentState? {
        guard var state = baseRideActivityState(at: now), let option = planner.selected, let step = planner.currentStep else { return nil }
        let index: Int
        switch step { case .walk(let i), .ride(let i): index = i }
        let ride = option.rides.indices.contains(index) ? option.rides[index] : nil
        state.rideIdentifier = ride?.id
        state.stepIdentifier = "\(index):\(state.phase.rawValue):" + (ride?.id ?? "final")
        typealias Next = RideActivityAttributes.ContentState.Next
        func boarding(_ ride: TransitRide) -> Next {
            Next(sign: RouteSign(ride.route), place: ride.route.towardLabel(direction: ride.direction))
        }
        func exitSign(_ access: StationAccess?) -> RideActivityAttributes.ContentState.Exit? {
            access.flatMap { $0.named ? .init(number: $0.exit, entering: $0.entering, spoken: $0.text) : nil }
        }
        if case .walk = step, option.walks.indices.contains(index) {
            let leg = option.walks[index]
            // With a bicycle in between, the exit belongs to the end of the walk that is under way.
            let access = leg.stationAccess, cyclingPhase = planner.cyclingPhase(at: index) ?? .toPickup
            if state.phase == .walking, leg.bike == nil || cyclingPhase == (access?.entering == true ? .fromDropoff : .toPickup) {
                state.exit = exitSign(access)
            }
            if [.walking, .transferring, .driving].contains(state.phase) { state.next = ride.map(boarding) }
            if state.phase == .driving { state.stepIdentifier! += planner.carRide == .aboard ? ":aboard" : ":called" }
            var meters = planner.walkingLegIndex == index ? planner.walkingProgress?.remainingDistance : planner.carLeg == index ? planner.drivingProgress?.remainingDistance : nil
            meters = meters ?? leg.distance
            if let bike = leg.bike {
                let current = meters ?? bike.totalMeters
                switch planner.cyclingPhase(at: index) ?? .toPickup {
                case .toPickup:
                    state.stepIdentifier! += ":pickup"
                    meters = max(0, current - bike.rideMeters - bike.fromDropoffMeters)
                    state.nextInstruction = AppText.text("借車後，騎至 %@ 還車", bike.dropoff.localizedName)
                    state.next = Next(symbol: "bicycle", place: bike.dropoff.localizedName)
                case .riding:
                    meters = max(0, current - bike.fromDropoffMeters)
                    state.nextInstruction = ride.map { AppText.text("還車後，前往 %@", $0.boarding.localizedName) }
                        ?? AppText.text("還車後，步行前往目的地")
                    state.next = ride.map { Next(sign: RouteSign($0.route), place: $0.boarding.localizedName) }
                        ?? Next(symbol: "figure.walk", place: planner.destination?.localizedName ?? "")
                case .fromDropoff:
                    state.stepIdentifier! += ":dropoff"
                    state.nextInstruction = ride.map { AppText.text("接著搭乘 %@", $0.route.localizedName) }
                }
            } else if state.phase == .walking, let ride {
                state.detail = AppText.text("接著搭乘 %@，往 %@", ride.route.localizedName, ride.route.localizedDestination(direction: ride.direction))
            }
            if state.phase != .waiting, !leg.internalTransfer { state.remainingMeters = meters }
            if state.phase == .waiting, let ride {
                state.headline = ride.boarding.localizedName
                state.detail = ride.route.towardLabel(direction: ride.direction)
            }
        } else if case .ride = step {
            // The exit to leave by is worth knowing before the doors open.
            if option.walks.indices.contains(index + 1), let access = option.walks[index + 1].stationAccess, !access.entering { state.exit = exitSign(access) }
            if option.rides.indices.contains(index + 1) {
                let next = option.rides[index + 1]
                state.nextInstruction = AppText.text("下車後轉乘 %@，往 %@", next.route.localizedName, next.route.localizedDestination(direction: next.direction))
                state.next = boarding(next)
            } else if option.walks.indices.contains(index + 1), let bike = option.walks[index + 1].bike {
                state.nextInstruction = AppText.text("下車後，前往 %@ 借車", bike.pickup.localizedName)
                state.next = Next(symbol: "bicycle", place: bike.pickup.localizedName)
            } else {
                state.nextInstruction = AppText.text("下車後步行至 %@", planner.destination?.localizedName ?? "")
                state.next = Next(symbol: "figure.walk", place: planner.destination?.localizedName ?? "")
            }
        }
        return state
    }
    private func baseRideActivityState(at now: Date) -> RideActivityAttributes.ContentState? {
        guard planner.started, !planner.arrived, let option = planner.selected, let step = planner.currentStep else { return nil }
        // A connector is still a walk or a bike ride until the boarding point is reached.
        // It must never borrow the next vehicle's countdown as the time to finish walking.
        if case .walk(let index) = step, option.walks.indices.contains(index) {
            let leg = option.walks[index]
            let ride = option.rides.indices.contains(index) ? option.rides[index] : nil
            if planner.carLeg == index {
                let aboard = planner.carRide == .aboard, name = ride?.boarding.localizedName ?? planner.destination?.localizedName ?? ""
                let seconds = planner.remainingDrive(at: index) ?? leg.drivingSeconds + leg.hailSeconds
                return .init(phase: .driving, sign: .driving, headline: name,
                    detail: aboard ? AppText.text("搭車前往 %@", name) : AppText.text("等車來，前往 %@", name),
                    target: seconds > 0 ? now.addingTimeInterval(seconds) : nil, status: AppText.text("預估時間"),
                    stopsLeft: nil, totalStops: nil, updatedAt: now, symbol: "car.fill", freshUntil: now.addingTimeInterval(120))
            }
            let progress = planner.walkingLegIndex == index ? planner.walkingProgress : nil
            let meters = progress?.hasConfirmedProgress == true ? progress!.remainingDistance : leg.distance ?? .infinity
            let walking = leg.streetDuration ?? leg.duration
            let seconds = progress?.hasConfirmedProgress == true ? progress!.remainingSeconds : walking
            let atBoarding = planner.leftCar == index || (leg.bike == nil || planner.cyclingPhase(at: index) == .fromDropoff) && !leg.internalTransfer && meters <= 30
                && (progress?.isFresh(at: now) == true || (walking ?? .infinity) <= 45)
            if ride == nil || !atBoarding {
                var phase: RideActivityAttributes.ContentState.Phase = leg.internalTransfer ? .transferring : .walking
                var headline = ride?.boarding.localizedName ?? planner.destination?.localizedName ?? ""
                var detail = leg.stationInstruction ?? (ride == nil ? AppText.text("步行前往目的地") : AppText.text("步行至 %@", headline))
                var remaining = seconds
                if let bike = leg.bike {
                    let phaseNow = planner.cyclingPhase(at: index) ?? .toPickup
                    let remainingMeters = meters.isFinite ? meters : bike.totalMeters
                    switch phaseNow {
                    case .toPickup:
                        headline = bike.pickup.localizedName
                        detail = AppText.text("走到 %@ 借 YouBike", headline)
                        remaining = bike.toPickupSeconds * min(1, max(0, remainingMeters - bike.rideMeters - bike.fromDropoffMeters) / max(1, bike.toPickupMeters))
                    case .riding:
                        phase = .cycling; headline = bike.dropoff.localizedName
                        detail = AppText.text("騎到 %@ 還車", headline)
                        remaining = bike.rideSeconds * min(1, max(0, remainingMeters - bike.fromDropoffMeters) / max(1, bike.rideMeters))
                    case .fromDropoff:
                        detail = AppText.text("已還車，步行到 %@", headline)
                        remaining = bike.fromDropoffSeconds * min(1, max(0, remainingMeters) / max(1, bike.fromDropoffMeters))
                    }
                } else if leg.internalTransfer { remaining = leg.duration }
                let target = remaining.flatMap { $0.isFinite && $0 > 0 ? now.addingTimeInterval($0) : nil }
                // Indoor transfers use the station instructions; do not require an underground GPS fix.
                let expiry = leg.internalTransfer ? now.addingTimeInterval(120)
                    : min(now.addingTimeInterval(120), progress?.confirmedAt?.addingTimeInterval(120) ?? now.addingTimeInterval(120))
                return .init(phase: phase, sign: phase == .cycling ? .cycling : .walking,
                    headline: headline, detail: detail, target: target,
                    status: target != nil ? AppText.text("預估時間") : remaining.map { $0 <= 0 } == true ? AppText.text("就在附近") : AppText.text("查看行程"),
                    stopsLeft: nil, totalStops: nil, updatedAt: now,
                    symbol: phase == .cycling ? "bicycle" : "figure.walk", freshUntil: expiry)
            }
        }
        switch step {
        case .walk(let index) where option.rides.indices.contains(index):
            let ride = option.rides[index]
            var target: Date?, status: String?
            if ride.route.mode == .bus {
                let boarding = boardingInformation(ride, at: now)
                target = boarding.seconds.map { now.addingTimeInterval($0) }
                status = boarding.seconds == nil ? boarding.label : boarding.source
            } else if let run = ride.train {
                target = run.departure.addingTimeInterval(Double(delay(of: run, at: now) ?? 0) * 60); status = metroWaitSource(ride, at: now, brief: true)
            } else if let seconds = metroArrival(ride, at: now) {
                target = now.addingTimeInterval(Double(seconds)); status = AppText.text("官方下一班列車")
            } else if let estimate = metroPlatformEstimate(ride, at: now) {
                if estimate.entering { status = AppText.text("進站中") }
                else { target = now.addingTimeInterval(estimate.seconds); status = metroWaitSource(ride, at: now) }
            } else if let headway = metroHeadway(ride, at: now) {
                target = now.addingTimeInterval(MetroNetwork.expectedWait(headway).typical); status = AppText.text("班距推估")
            } else { status = AppText.text("營運時間外") }
            return .init(phase: .waiting, sign: RouteSign(ride.route),
                         headline: ride.route.towardLabel(direction: ride.direction),
                         detail: ride.boarding.localizedName, target: target, status: status,
                         stopsLeft: nil, totalStops: nil, updatedAt: now,
                         symbol: ride.route.mode.symbol, freshUntil: now.addingTimeInterval(120))
        case .ride(let index) where option.rides.indices.contains(index):
            let ride = option.rides[index]
            let left = ride.route.mode == .bus ? onboardStops(for: ride, at: now).count : metroRemaining(ride, at: now).stops.count
            let seconds = onboardSecondsToAlight(ride, at: now)
            var expiry = now.addingTimeInterval(120)
            var source = AppText.text("預估時間")
            if ride.route.mode == .bus {
                let phone = onboardProgress.flatMap { $0.rideID == ride.id ? $0.confirmedAt : nil }
                let observed = [phone, onboardVehicle(for: ride)?.observedAt].compactMap { $0 }.max()
                expiry = min(expiry, (observed ?? boardedAt ?? now).addingTimeInterval(120))
            } else {
                source = metroPositionLabel(metroRemaining(ride, at: now).source, detailed: false)
            }
            return .init(phase: .riding, sign: RouteSign(ride.route), headline: ride.alighting.localizedName,
                         detail: AppText.remainingStops(left), target: seconds.map { now.addingTimeInterval($0) },
                         status: seconds == nil ? AppText.text("依行程進度") : source,
                         stopsLeft: left, totalStops: ride.stopCount, updatedAt: now,
                         symbol: ride.route.mode.symbol, freshUntil: expiry)
        default: return nil
        }
    }
    func openPendingSavedJourney() {
        if pendingDepartureReminder { openDepartureReminder() }
        guard let id = pendingSavedJourneyID, !metadata.routes.isEmpty else { return }
        pendingSavedJourneyID = nil
        guard !planner.started, let saved = commutes.journeys.first(where: { $0.id == id }) else { return }
        previewSavedJourney(saved); showSavedJourneyRequested = true
    }
    /// Links from the widget and the Live Activity.
    func open(_ url: URL) {
        guard url.scheme == "taipeibus" else { return }
        switch url.host {
        case "journey": resumeCurrentJourney()
        case "pro": if !purchases.hasPro { showingProPlans = true }
        case "commute":
            guard !planner.started, let id = UUID(uuidString: url.lastPathComponent),
                  commutes.journeys.contains(where: { $0.id == id }) else { return }
            pendingSavedJourneyID = id; openPendingSavedJourney()
        default: break
        }
    }
    func resumeCurrentJourney() {
        guard planner.started, !planner.arrived else { return }
        showingProPlans = false; showingArrivingVehicles = false; showingRideStops = false; selectedBikeStationID = nil
        clearWalkingMap(); resumeJourneyRequested = true
    }
}

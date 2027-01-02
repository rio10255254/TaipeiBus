import SwiftUI
import Combine
import UIKit
import TransitCore

// What the assistant may do with the journey: read it, and change it once the rider agrees.
extension TransitAppModel {
    var activeRoutePreference: RoutePreference {
        purchases.hasPro ? (tripPreference ?? commutes.preference) : .balanced
    }
    struct JourneySuggestion: Identifiable {
        let option: JourneyOption
        let origin: TravelPlace
        let activeID: String
        let activeStep: Int
        let createdAt: Date
        let savedSeconds: Double?
        var id: String { option.id }
    }
    var visibleJourneySuggestion: JourneySuggestion? {
        guard let suggestion = journeySuggestion, canConsiderJourneyAlternative,
              suggestion.activeID == planner.selectedID, suggestion.activeStep == planner.stepIndex,
              Date().timeIntervalSince(suggestion.createdAt) < 120,
              // Making an offer takes a fresh, accurate fix. Once made it stays put while the location
              // goes quiet for a moment, instead of vanishing under the finger and coming back.
              let point = location.usableCoordinate, point.distance(to: suggestion.origin.coordinate) < 120 else { return nil }
        return suggestion
    }
    private var canConsiderJourneyAlternative: Bool {
        guard isActive, planner.started, !planner.arrived, case .walk(let index) = planner.currentStep,
              let option = planner.selected, option.walks.indices.contains(index),
              // A car that has been called, or is being ridden in, is not turned round for another route.
              !option.walks[index].drives else { return false }
        // Still inside the station: a walk measured from the platform forgets the way out, so another
        // route looks quicker than it is.
        if let point = location.usableCoordinate, planner.insideStation(index: index, at: point) { return false }
        if let bike = option.walks[index].bike {
            // Near a dock or already riding, the rider may be holding a rented bicycle.
            // Preserve that commitment; the existing station-replacement flow handles it.
            guard planner.walkingLegIndex == index, let progress = planner.walkingProgress, progress.locationConfirmed,
                  let fix = progress.lastFix, Date().timeIntervalSince(fix) < 20,
                  planner.cyclingPhase(at: index) == .toPickup,
                  let point = location.usableCoordinate, point.distance(to: bike.pickup.coordinate) > 85 else { return false }
        }
        return true
    }
    func clearJourneySuggestion() {
        alternativeJourneyTask?.cancel(); alternativeJourneyTask = nil
        alternativeJourneyGeneration = UUID(); alternativePlanner.finish(); journeySuggestion = nil
    }
    func dismissJourneySuggestion() {
        if let suggestion = journeySuggestion { dismissedJourneySuggestions[suggestion.id] = Date() }
        journeySuggestion = nil
        Haptics.selection()
    }
    func considerJourneyAlternative(force: Bool = false) {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--usability-fixture"), previewNotice != nil { return }
#endif
        guard canConsiderJourneyAlternative else { if alternativeJourneyTask != nil || journeySuggestion != nil { clearJourneySuggestion() }; return }
        // A change of buses that has just been lost is no moment to wait for the next look round.
        let since = Date().timeIntervalSince(alternativeCheckedAt), now = planner.selected.flatMap { journeyDuration($0, at: Date()) }
        let slipped = now.flatMap { now in watchedTrip.map { $0.id == planner.selectedID && now.hasSlipped(since: $0.timing, by: 600) } } ?? false
        if !slipped { watchedTrip = now.flatMap { timing in planner.selectedID.map { (id: $0, timing: timing) } } }
        guard alternativeJourneyTask == nil, force || since >= 60 || (slipped && since >= 15),
              let point = location.usableCoordinate, let accuracy = location.accuracy, accuracy <= 35,
              let fix = location.updatedAt, Date().timeIntervalSince(fix) < 20,
              let active = planner.selected, let destination = planner.destination else { return }
        let date = Date(), step = planner.stepIndex
        guard let timing = journeyDuration(active, at: date) else { return }
        alternativeCheckedAt = date; watchedTrip = (id: active.id, timing: timing)
        let generation = UUID(); alternativeJourneyGeneration = generation
        let start = TravelPlace(name: "目前位置", address: "", coordinate: point, englishName: "Current location")
        var settings = liveSettings; settings.planning = effectivePlanning
        alternativeJourneyTask = Task { [weak self] in
            guard let self else { return }
            let option = await self.alternativePlanner.resolveRemaining(metadata: self.metadata, from: start, to: destination,
                settings: settings, snapshot: self.snapshot, forecast: self.arrivalForecast,
                bikes: self.bikeNetwork, availability: self.bikeAvailability, cacheFrom: self.planner)
            guard !Task.isCancelled, generation == self.alternativeJourneyGeneration else { return }
            self.alternativeJourneyTask = nil
            guard self.canConsiderJourneyAlternative, self.planner.selectedID == active.id, self.planner.stepIndex == step,
                  let option, self.planner.canUse(option), let currentPoint = self.location.usableCoordinate,
                  currentPoint.distance(to: point) < 120, self.effectivePlanning == settings.planning else { return }
            if let dismissed = self.dismissedJourneySuggestions[option.id], Date().timeIntervalSince(dismissed) < 300 { return }
            self.journeySuggestion = self.assessedAlternative(option, from: start, at: Date())
        }
    }
    func assessedAlternative(_ option: JourneyOption, from start: TravelPlace, at date: Date) -> JourneySuggestion? {
        guard let active = planner.selected, planner.canUse(option), let timing = planner.duration(option, at: date),
              let current = journeyDuration(active, at: date) else { return nil }
        let usable = planner.canContinueSelected(), first = planner.stepIndex / 2
        let futureBikes = active.walks.dropFirst(first).compactMap(\.bike)
        let currentScore = JourneyPreferenceCost.score(elapsed: current.totalSeconds,
            walking: max(0,current.walkingSeconds-current.cyclingSeconds), waiting: current.waitingSeconds,
            transfers: max(0,active.rides.count-first-1), rentals: futureBikes.count,
            unknownWaits: current.unknownWaits, preferences: effectivePlanning)
        let candidateScore = planner.preferenceScore(option, at: date)
        guard candidateScore.isFinite, (!usable || timing.unknownWaits <= current.unknownWaits),
              (!usable || candidateScore < currentScore - 60),
              // Nobody gives up a trip for one that hangs on a change that may well fail.
              JourneyRevisionPolicy.shouldOffer(current: current.totalSeconds, alternative: timing.totalSeconds + (timing.change?.seconds ?? 0), currentUsable: usable) else { return nil }
        return JourneySuggestion(option: option, origin: start, activeID: active.id, activeStep: planner.stepIndex, createdAt: date,
            savedSeconds: usable && current.unknownWaits == 0 && timing.unknownWaits == 0 ? max(0,current.totalSeconds-timing.totalSeconds) : nil)
    }
    private func sayTheOfferLapsed() {
        let message = AppText.text("情況剛有變化，先維持原路線")
        lapsedOffer = message
        Haptics.selection()
        UIAccessibility.post(notification: .announcement, argument: message)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            self?.lapsedOffer = nil
        }
    }
    func acceptJourneySuggestion() {
        // The offer was on screen when it was tapped, so a location that has gone quiet since (a station
        // entrance, tall buildings) does not undo the choice. Only a trip that really changed does.
        guard let suggestion = journeySuggestion, canConsiderJourneyAlternative,
              suggestion.activeID == planner.selectedID, suggestion.activeStep == planner.stepIndex,
              Date().timeIntervalSince(suggestion.createdAt) < 180,
              (location.usableCoordinate ?? location.displayCoordinate).map({ $0.distance(to: suggestion.origin.coordinate) < 120 }) ?? true,
              assessedAlternative(suggestion.option, from: suggestion.origin, at: Date()) != nil,
              planner.adoptRemaining(suggestion.option, from: suggestion.origin) else {
#if DEBUG
            debugActions.append("switch-refused:fix\(location.updatedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1)")
#endif
            clearJourneySuggestion(); alternativeCheckedAt = .distantPast; considerJourneyAlternative(force: true)
            sayTheOfferLapsed(); return
        }
        clearJourneySuggestion(); activeSavedJourneyID = nil
        alightReminder.reset(); boardedVehicle = nil; boardedAt = nil; selectedTrainID = nil; followingTrain = false
        clearSelection(); anchorBoardedVehicle(); updateLiveSurfaces()
        Haptics.stage()
    }
    func applyPersonalPreferences() {
        var settings = liveSettings
        settings.planning = activeRoutePreference.applying(to: settings.planning)
        guard settings.planning != effectivePlanning else { return }
        effectivePlanning = settings.planning; planner.updateSettings(settings)
        if !planner.started, planner.destination != nil, !metadata.routes.isEmpty { planner.plan(metadata:metadata) }
    }
    func setTripPreference(_ value: RoutePreference) {
        guard purchases.hasPro else { return }
        tripPreference = value; applyPersonalPreferences()
    }
    /// What 用一句話規劃 understood, shown above the routes it started so the rider can see and change it.
    struct AssistantTrip {
        var request: String
        var destination: TravelPlace
        /// Other search results for the same words, offered as 「不是這裡？」.
        var alternatives: [TravelPlace]
        /// nil means the current location.
        var origin: TravelPlace?
        var mode: AssistantTravelMode
        var preference: RoutePreference
        /// nil means leaving now.
        var departure: Date? = nil
        /// An arrival time, worked back to a departure by the planner.
        var arriveBy: Date? = nil
        /// Set when a requested preference could not be applied, e.g. without Pro.
        var note: String?
        /// The later stops of 「先去…然後再去…」 in the rider's words (「B、C」), offered once this leg is planned.
        var nextStop: String? = nil
        var constraints = TripConstraints()
        /// Who read the sentence, e.g. Claude Haiku 5.5, shown in small print under the routes.
        var answeredBy: String? = nil
        /// Every stop of 「先去 A 再去 B」 in order. The routes show one leg at a time; the map numbers
        /// each stop once its place is known.
        var stops: [Stop] = []
        var leg = 0
        /// The first leg's start (nil = current location) and time, to show it again later.
        var start: TravelPlace?
        var startDeparture: Date?
        var startArriveBy: Date?
        /// When each later leg leaves: when the one before it is expected to arrive, plus a little.
        var legDepartures: [Int: Date] = [:]
        struct Stop { var name: String; var place: TravelPlace? }
    }
    /// Numbered pins for the map: every known stop of a trip with several stops.
    var assistantStopPins: [(number: Int, place: TravelPlace)] {
        guard let trip = assistantTrip, trip.stops.count > 1 else { return [] }
        return trip.stops.enumerated().compactMap { index, stop in stop.place.map { (index + 1, $0) } }
    }
    func resolveAssistantStop(_ index: Int, place: TravelPlace) {
        guard assistantTrip?.stops.indices.contains(index) == true else { return }
        assistantTrip?.stops[index].place = place
        assistantStopsRevision += 1
    }
    /// Shows one leg of a trip with several stops. A later leg leaves when the leg before it is
    /// expected to arrive (it used to restart at 現在出發).
    /// Once the leg before it has been followed to its end, the next leg leaves now, from that stop.
    func showAssistantLeg(_ index: Int) {
        guard var trip = assistantTrip, trip.stops.indices.contains(index), index != trip.leg,
              let destination = trip.stops[index].place, !planner.started || planner.arrived else { return }
        let arrived = planner.started
        if arrived { alightReminder.reset(); boardedVehicle = nil; boardedAt = nil; rideActivity.endAll() }
        let origin = index == 0 ? trip.start : trip.stops[index - 1].place
        var departure: Date?, arriveBy: Date?
        if arrived {
            trip.legDepartures[index] = nil
        } else if index == 0 {
            departure = trip.startDeparture; arriveBy = trip.startArriveBy
        } else if index == trip.leg + 1, let arrival = planner.expectedArrival ?? planner.scheduledDeparture?.addingTimeInterval(45 * 60) {
            // No timing for the leg before (待確認): a typical trip length rather than 現在.
            departure = arrival.addingTimeInterval(5 * 60); trip.legDepartures[index] = departure
        } else {
            departure = trip.legDepartures[index]
        }
        planner.finish(); clearWalkingMap(); clearSelection()
        planner.preferredMode = trip.mode; planner.schedule(departure, arriveBy: arriveBy); planner.constraints = trip.constraints
        trip.leg = index; trip.origin = origin; trip.destination = destination; trip.alternatives = []
        trip.departure = planner.scheduledDeparture; trip.arriveBy = planner.arrivalDeadline
        assistantTrip = trip
        if let origin { planner.setOrigin(origin, metadata: metadata) }
        else { planner.useLocation(location.usableCoordinate, metadata: metadata); if location.usableCoordinate == nil { location.request() } }
        planner.setDestination(destination, metadata: metadata, currentLocation: location.usableCoordinate)
        assistantStopsRevision += 1
    }
    /// Keep the routes, drop what was understood (the banner's ✕).
    func forgetAssistantTrip() {
        assistantTrip = nil
        planner.preferredMode = .any
        if !planner.started { planner.plan(metadata: metadata) }
    }
    /// The understanding only describes the trip it started; another destination hides it.
    var currentAssistantTrip: AssistantTrip? {
        guard let trip = assistantTrip, let destination = planner.destination, destination.id == trip.destination.id else { return nil }
        return trip
    }

    /// Plans what 用一句話規劃 understood. No origin means the current location. Without Pro a requested
    /// preference falls back to the recommendation, and the note says so.
    func previewAssistantJourney(request: String, origin: TravelPlace?, destination: TravelPlace, alternatives: [TravelPlace] = [],
                                 preference: RoutePreference, mode: AssistantTravelMode = .any, departure: Date? = nil, arriveBy: Date? = nil,
                                 nextStop: String? = nil, constraints: TripConstraints = TripConstraints(), answeredBy: String? = nil) {
        guard destination.coordinate.isInTaiwan, origin.map({ $0.coordinate.isInTaiwan }) ?? true else { return }
        planner.finish(); clearWalkingMap(); clearSelection(); activeSavedJourneyID = nil
        planner.preferredMode = mode; planner.schedule(departure, arriveBy: arriveBy); planner.constraints = constraints
        tripPreference = purchases.hasPro ? preference : nil; applyPersonalPreferences()
        let note = preference != .balanced && !purchases.hasPro
            ? AppText.text("「%@」需要 Pro，這次使用推薦路線。", preference.title) : nil
        let next = nextStop.flatMap { $0.isEmpty ? nil : $0 }
        assistantTrip = AssistantTrip(request: request, destination: destination,
            alternatives: alternatives.filter { $0.id != destination.id }, origin: origin, mode: mode,
            preference: preference, departure: planner.scheduledDeparture,
            arriveBy: planner.arrivalDeadline, note: note, nextStop: next,
            constraints: constraints, answeredBy: answeredBy,
            stops: Self.stops(destination, then: next),
            start: origin, startDeparture: planner.scheduledDeparture, startArriveBy: planner.arrivalDeadline)
        assistantStopsRevision += 1
        if let origin { planner.setOrigin(origin, metadata: metadata) }
        else { planner.useLocation(location.usableCoordinate, metadata: metadata); if location.usableCoordinate == nil { location.request() } }
        planner.setDestination(destination, metadata: metadata, currentLocation: location.usableCoordinate)
    }
    /// Every stop of the trip: the first place, then each later one by name until it is found.
    private static func stops(_ first: TravelPlace, then later: String?) -> [AssistantTrip.Stop] {
        let names = TripStops.split(later ?? "")
        guard !names.isEmpty else { return [] }
        return [AssistantTrip.Stop(name: first.localizedName, place: first)] + names.map { AssistantTrip.Stop(name: $0, place: nil) }
    }
    /// 「不是這裡？」: plan the same request to another of its search results.
    func switchAssistantDestination(_ place: TravelPlace) {
        guard let trip = assistantTrip else { return }
        previewAssistantJourney(request: trip.request, origin: trip.origin, destination: place,
            alternatives: [trip.destination] + trip.alternatives, preference: trip.preference, mode: trip.mode,
            departure: trip.departure, arriveBy: trip.arriveBy, nextStop: trip.nextStop, constraints: trip.constraints,
            answeredBy: trip.answeredBy)
    }
    /// Applies a change said on the route screen (「改騎車」, 「晚一點」, 「不要搭公車」) in one new plan.
    /// `answeredBy` is who read the change; nil keeps the earlier credit (lifting a limit reads nothing).
    func applyAssistantChange(_ change: AssistantChange, request: String, answeredBy: String? = nil) {
        guard var trip = assistantTrip, !planner.started else { return }
        if let answeredBy { trip.answeredBy = answeredBy }
        if let mode = change.mode { trip.mode = mode; planner.preferredMode = mode }
        if let raw = change.preference, let preference = RoutePreference(rawValue: raw.rawValue) {
            trip.preference = preference
            tripPreference = purchases.hasPro ? preference : nil; applyPersonalPreferences()
            trip.note = preference != .balanced && !purchases.hasPro ? AppText.text("「%@」需要 Pro，這次使用推薦路線。", preference.title) : nil
        }
        if let constraints = change.constraints { trip.constraints = constraints; planner.constraints = constraints }
        switch change.time {
        case .now?: planner.schedule(nil)
        case .depart(let date)?: planner.schedule(date)
        case .arrive(let date)?: planner.schedule(nil, arriveBy: date)
        case nil: break
        }
        trip.departure = planner.scheduledDeparture; trip.arriveBy = planner.arrivalDeadline
        // New later stops replace the ones after this leg; the stops already passed stay numbered.
        if !change.next.isEmpty {
            trip.nextStop = change.next
            let kept = trip.stops.isEmpty ? [AssistantTrip.Stop(name: trip.destination.localizedName, place: trip.destination)]
                : Array(trip.stops.prefix(trip.leg + 1))
            trip.stops = kept + TripStops.split(change.next).map { AssistantTrip.Stop(name: $0, place: nil) }
            assistantStopsRevision += 1
        }
        trip.request = request
        assistantTrip = trip
        planner.plan(metadata: metadata)
    }
    /// 「幾點出發」: nil plans for now with live buses; a later time plans on that day's timetables and headways.
    /// An arrival time (「三點前到」) is worked back to the latest sensible departure.
    func setJourneyDeparture(_ departure: Date?, arriveBy: Date? = nil) {
        guard !planner.started else { return }
        planner.schedule(departure, arriveBy: arriveBy)
        if assistantTrip != nil {
            assistantTrip?.departure = planner.scheduledDeparture; assistantTrip?.arriveBy = planner.arrivalDeadline
        }
        planner.plan(metadata: metadata)
    }
    /// The way-of-travelling chip, for any trip: a planned-from-a-sentence trip keeps it too.
    func setTravelMode(_ mode: AssistantTravelMode) {
        guard !planner.started else { return }
        if assistantTrip != nil { assistantTrip?.mode = mode }
        planner.preferredMode = mode
        planner.plan(metadata: metadata)
    }
    func setAssistantMode(_ mode: AssistantTravelMode) {
        guard assistantTrip != nil, !planner.started else { return }
        assistantTrip?.mode = mode
        planner.preferredMode = mode
        planner.plan(metadata: metadata)
    }
    /// Opening a saved trip stays free after Pro ends; its saved route preference only applies with Pro.
    func previewSavedJourney(_ saved: SavedJourney) {
        guard saved.valid else { return }
        planner.finish(); clearWalkingMap(); clearSelection()
        activeSavedJourneyID = saved.id
        tripPreference = purchases.hasPro ? saved.preference : nil; applyPersonalPreferences()
        previewTrip(from: saved.origin, to: saved.destination)
    }
    /// From where the rider is when no start is given.
    func previewTrip(from origin: TravelPlace?, to destination: TravelPlace) {
        if let origin { planner.setOrigin(origin,metadata:metadata) }
        else { planner.useLocation(location.usableCoordinate,metadata:metadata); if location.usableCoordinate == nil { location.request() } }
        planner.setDestination(destination,metadata:metadata,currentLocation:location.usableCoordinate)
    }
}

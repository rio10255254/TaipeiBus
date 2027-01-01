import SwiftUI
import MapKit
import TransitCore

/// A YouBike connection inside one journey leg: walk to a station that has bikes, ride to a
/// station that has somewhere to return it, walk on from there. The riding portion uses
/// Apple cycling directions and their travel time, separately from the two pedestrian legs.
struct BikeLeg: Sendable {
    var pickup: BikeStation
    var dropoff: BikeStation
    /// What each station reported when the trip was planned.
    var bikes: Int
    var docks: Int
    var handlingSeconds: Double
    var toPickup: [Coordinate] = []
    var toPickupMeters: Double = 0
    var toPickupSeconds: Double = 0
    var ride: [Coordinate] = []
    var rideMeters: Double = 0
    var rideSeconds: Double = 0
    var fromDropoff: [Coordinate] = []
    var fromDropoffMeters: Double = 0
    var fromDropoffSeconds: Double = 0
    var walkingSeconds: Double { toPickupSeconds + fromDropoffSeconds }
    var walkingMeters: Double { toPickupMeters + fromDropoffMeters }
    var cyclingSeconds: Double { rideSeconds + handlingSeconds }
    var ridingMinutes: Int { max(1, Int(ceil(rideSeconds / 60))) }
    var totalSeconds: Double { walkingSeconds + cyclingSeconds }
    var totalMeters: Double { walkingMeters + rideMeters }
    var connection: BikeConnection {
        BikeConnection(pickup: pickup, dropoff: dropoff, bikes: bikes, docks: docks,
            accessMeters: toPickupMeters, rideMeters: rideMeters, egressMeters: fromDropoffMeters,
            accessSeconds: toPickupSeconds, rideSeconds: rideSeconds, egressSeconds: fromDropoffSeconds, handlingSeconds: handlingSeconds)
    }
    var coordinates: [Coordinate] { toPickup + ride + fromDropoff }
    func remaining(meters: Double) -> (total: Double, cycling: Double, handling: Double) {
        guard meters.isFinite else { return (totalSeconds, cyclingSeconds, handlingSeconds) }
        let distance = min(totalMeters, max(0, meters))
        if distance > rideMeters + fromDropoffMeters {
            let foot = toPickupSeconds * min(1, (distance - rideMeters - fromDropoffMeters) / max(1, toPickupMeters))
            return (foot + cyclingSeconds + fromDropoffSeconds, cyclingSeconds, handlingSeconds)
        }
        if distance > fromDropoffMeters {
            let ridden = rideSeconds * min(1, (distance - fromDropoffMeters) / max(1, rideMeters))
            let docking = handlingSeconds / 2
            return (ridden + docking + fromDropoffSeconds, ridden + docking, docking)
        }
        return (fromDropoffSeconds * min(1, distance / max(1, fromDropoffMeters)), 0, 0)
    }
    /// Which part of the leg the rider is in, from how far along the leg they are.
    enum Phase { case toPickup, riding, fromDropoff }
    func phase(remainingMeters: Double) -> Phase {
        if remainingMeters > rideMeters + fromDropoffMeters { return .toPickup }
        return remainingMeters > fromDropoffMeters ? .riding : .fromDropoff
    }
}

/// Built from a planned connection; the street geometry is filled in when the leg is verified.
extension BikeLeg {
    init(_ connection: BikeConnection) {
        self.init(pickup: connection.pickup, dropoff: connection.dropoff, bikes: connection.bikes,
                  docks: connection.docks, handlingSeconds: connection.handlingSeconds,
                  toPickupMeters: connection.accessMeters, toPickupSeconds: connection.accessSeconds,
                  rideMeters: connection.rideMeters, rideSeconds: connection.rideSeconds,
                  fromDropoffMeters: connection.egressMeters, fromDropoffSeconds: connection.egressSeconds)
    }
}

/// How a walk passes through a metro station: the sentence that is read out, and the exit sign shown for it.
struct StationAccess: Sendable, Equatable {
    let text: String
    /// The number on the exit's sign; nil for an unnumbered exit or when no exit is known.
    var exit: String? = nil
    var entering = true
    /// Whether an actual exit was chosen, so its sign can be shown.
    var named = false
    static func entering(_ exit: MetroExit) -> StationAccess {
        .init(text: AppText.text("從 %@ 進站", AppLanguage.current == .english ? exit.englishName : exit.name), exit: exit.number, named: true)
    }
    static func leaving(_ exit: MetroExit) -> StationAccess {
        .init(text: AppText.text("從 %@ 出站", AppLanguage.current == .english ? exit.englishName : exit.name), exit: exit.number,
              entering: false, named: true)
    }
}
struct WalkingEntrance: Sendable {
    let from: Coordinate
    let to: Coordinate
    let access: StationAccess?
}
struct WalkingLeg: Sendable {
    var from: Coordinate
    var to: Coordinate
    var coordinates: [Coordinate] = []
    var distance: Double?
    var duration: TimeInterval?
    var instructions: [String] = []
    /// The same directions placed on `coordinates`, for the turn that comes next while walking.
    var turns: [WalkingTurn] = []
    var road: RouteLine?
    var stationSeconds: Double = 0
    var stationAccess: StationAccess? = nil
    var stationInstruction: String? { stationAccess?.text }
    var internalTransfer = false
    /// Both ends belong to one train station. Street directions do not know its concourse and may lead around the tracks.
    var throughStation = false
    /// Driven, not walked: no local transit goes between this door and the station.
    var drives = false
    /// Calling a taxi and waiting for it, inside `duration` like the station's halls.
    var hailSeconds: Double = 0
    var minimumDuration: Double = 0
    var streetDuration: Double? = nil
    /// Set when this leg is ridden rather than walked.
    var bike: BikeLeg? = nil
    var plannedStartAfter: Double = 0
    var temporaryStreetFailure = false
    var entranceAlternatives: [WalkingEntrance] = []
    var verified: Bool { duration != nil }
    var cyclingSeconds: Double { bike?.cyclingSeconds ?? 0 }
    var stationAllowance: Double {
        let total = max(0, duration ?? 0)
        if internalTransfer { return total }
        return min(total, max(0, total - hailSeconds - (streetDuration ?? max(0, total - stationSeconds - hailSeconds))))
    }
    /// Only the parts of this leg that are walked; a cycling leg keeps its ridden path apart.
    var footPaths: [[Coordinate]] {
        if let bike { return [bike.toPickup, bike.fromDropoff].filter { $0.count >= 2 } }
        if drives { return [] }
        return coordinates.count >= 2 ? [coordinates] : []
    }
    /// On the road, without the wait for the taxi or the way to the platform.
    var drivingSeconds: Double { drives ? max(0, (duration ?? 0) - stationAllowance - hailSeconds) : 0 }
    /// What a taxi's meter will about show, when the county's rate is known.
    func taxiFare(at date: Date) -> (amount: Int, published: Bool) {
        TaxiRide.fare(from: from, to: to, meters: distance, seconds: verified ? drivingSeconds : nil, at: date)
    }
    /// Beside a walking symbol the minutes need no word for it.
    var shortTimeLabel: String {
        guard bike == nil, !drives, let duration, duration >= 30 else { return timeLabel }
        return AppText.minutes(Int(ceil(duration / 60)))
    }
    var timeLabel: String {
        if let bike, verified { return AppText.text("騎車 %@ 分", bike.ridingMinutes) }
        if bike != nil { return AppText.text("YouBike 路線待確認") }
        if drives { return duration.map { _ in AppText.text("車程約 %@ 分", Int(ceil(max(60, drivingSeconds) / 60))) } ?? AppText.text("開車路線待確認") }
        return duration.map { $0 < 30 ? AppText.text("就在附近") : AppText.text("步行 %@ 分", Int(ceil($0 / 60))) } ?? AppText.text("步行路線待確認")
    }
}

struct JourneyOption: Identifiable, Sendable {
    let id: String
    let trip: TransitTrip?
    var walks: [WalkingLeg]
    var walkIssue: String?
    var rides: [TransitRide] { trip?.rides ?? [] }
    var walkingOnly: Bool { trip == nil && walks.allSatisfy { $0.bike == nil && !$0.drives } }
    /// By taxi or Uber from door to door.
    var taxiOnly: Bool { trip == nil && walks.contains(where: \.drives) }
    /// A taxi by choice, for the whole way or to and from the metro. Other driven legs lie where no transit goes.
    var hailed: Bool { taxiOnly || trip?.variant.hasPrefix("taxi-") == true }
    /// The taxis of the trip together; nil without one, or where a county's rate is not known.
    func taxiFare(at date: Date) -> Int? {
        let fares = walks.filter(\.drives).map { $0.taxiFare(at: date) }
        return fares.isEmpty || fares.contains { !$0.published } ? nil : fares.reduce(0) { $0 + $1.amount }
    }
    /// A trip made entirely by YouBike, with no bus or train.
    var bikeOnly: Bool { trip == nil && walks.contains { $0.bike != nil } }
    /// The adult fare of the trains, nil without a train or when one has none published.
    var trainFare: Int? {
        let trains = rides.compactMap(\.train)
        guard !trains.isEmpty, trains.allSatisfy({ $0.fare != nil }) else { return nil }
        return trains.reduce(0) { $0 + $1.fare! }
    }
    /// Coaches from city to city. Their fares are not published with the timetables: about NT$1.8 a kilometre
    /// ranks them beside the trains, and no amount is ever shown.
    var coaches: [TransitRide] { rides.filter { $0.route.mode == .bus && $0.boarding.coordinate.distance(to: $0.alighting.coordinate) >= 30_000 } }
    /// What the seats and any car on the way cost, on the planner's scale (RailPlanner.cost). 區間車 is a
    /// city fare like the metro's, which nothing else here is charged for.
    func expense(at date: Date) -> Double {
        var total: Double = 0
        for run in rides.compactMap(\.train) where !run.kind.isLocal { total += Double(run.fare ?? 0) * 6 }
        for ride in coaches { total += ride.boarding.coordinate.distance(to: ride.alighting.coordinate) / 1_000 * 1.25 * 1.8 * 6 }
        for leg in walks where leg.drives { total += TaxiRide.expense(leg.taxiFare(at: date).amount) }
        return total
    }
    var cycles: Bool { walks.contains { $0.bike != nil } }
    var cyclingSeconds: Double { walks.reduce(0) { $0 + $1.cyclingSeconds } }
    /// The station this trip rents a bike from, while one is still to be rented.
    var bikeLegIndex: Int? { walks.firstIndex { $0.bike != nil } }
    var verified: Bool { walks.allSatisfy(\.verified) }
    var walkingTimeLabel: String {
        guard verified else { return AppText.text("步行路線待確認") }
        let minutes = Int(ceil(walks.compactMap(\.duration).reduce(0, +) / 60))
        return AppText.text("步行 %@ 分", max(1, minutes))
    }
    var coordinates: [Coordinate] {
        rides.flatMap(\.coordinates) + walks.flatMap(\.coordinates) + walks.flatMap { [$0.from, $0.to] }
    }
}

enum JourneyStep: Equatable {
    case walk(Int), ride(Int)
}

private actor TripNetwork {
    private var planner: MultimodalPlanner?
    private var key = ""
    private var builtAt = Date.distantPast
    private func prepared(for metadata: TransitMetadata) -> MultimodalPlanner {
        let signature = metadata.revision.uuidString
        if let planner, key == signature, Date().timeIntervalSince(builtAt) <= 86_400 { return planner }
        let made = MultimodalPlanner(metadata: metadata)
        planner = made; key = signature; builtAt = Date()
        return made
    }
    func options(metadata: TransitMetadata, from: Coordinate, to: Coordinate, preferences: LiveSettings.Planning,
                 estimates: EstimateFeed, at date: Date = Date(), bikeNetwork: BikeNetwork = .empty, bikeAvailability: BikeAvailability? = nil,
                 onPreliminary: (@Sendable ([TransitTrip]) -> Void)? = nil) -> [TransitTrip] {
        guard !Task.isCancelled else { return [] }
        let ready = prepared(for: metadata)
        let budget = JourneySearchBudget(distance: from.distance(to: to), cycling: preferences.bikeRouting && bikeAvailability != nil)
        guard !Task.isCancelled else { return [] }
        return ready.plan(from: from, to: to, maximumWalk: preferences.expandedWalkMeters, limit: budget.candidates,
                             preferences: preferences, estimates: estimates, at: date, bikeNetwork: bikeNetwork, bikeAvailability: bikeAvailability,
                             onPreliminary: onPreliminary)

    }
    /// A taxi to or from the metro, where that saves enough on the city's trips.
    func taxis(from trips: [TransitTrip], origin: Coordinate, destination: Coordinate, preferences: LiveSettings.Planning,
               estimates: EstimateFeed, at date: Date) -> [TransitTrip] {
        guard !Task.isCancelled else { return [] }
        return TaxiConnections.trips(from: trips, origin: origin, destination: destination, at: date, estimates: estimates, preferences: preferences)
    }
    /// Door to door by train. The city planner above takes the rider to the station and on from the other one.
    func trains(_ rail: RailPlanner, metadata: TransitMetadata, from: Coordinate, to: Coordinate, preferences: LiveSettings.Planning,
                estimates: EstimateFeed, at date: Date, deadline: Date?, now: Bool) -> [TransitTrip] {
        guard !Task.isCancelled else { return [] }
        // Asked from several threads at once: the planner itself, not this actor.
        let ready = prepared(for: metadata)
        return TrainTripPlanner(rail: rail, metadata: metadata, preferences: preferences)
            .plan(from: from, to: to, at: date, deadline: deadline, now: now, estimates: estimates) { a, b, at, live in
                ready.plan(from: a, to: b, maximumWalk: preferences.expandedWalkMeters,
                             limit: JourneySearchBudget(distance: a.distance(to: b), cycling: false).candidates,
                             preferences: preferences, estimates: live ? estimates : .init(), at: at)
            }
    }
}

@MainActor
final class JourneyPlannerModel: ObservableObject {
    @Published private(set) var origin: TravelPlace?
    @Published private(set) var destination: TravelPlace?
    @Published private(set) var usingLocation = true
    @Published private(set) var options: [JourneyOption] = [] { didSet { arrangeShown() } }
    /// The same routes in the order on the screen. `options` leads with the recommendation at every moment; what
    /// the rider is reading or choosing from stays where it is.
    var shownOptions: [JourneyOption] {
        let known = Dictionary(options.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return shownOrder.compactMap { known[$0.id] }
    }
    private var shownOrder: [SteadyOrder.Entry] = []
    private var lastMove = Date.distantPast
    /// The next list may take the order of the ranking.
    private var ranksNext = true
    /// Every route is laid out and being read, so not even a new recommendation moves them.
    var readingAll = false
    /// A row has just come to stand where another one was: the tap was meant for that one.
    var justMoved: Bool { justPromoted || Date().timeIntervalSince(lastMove) < 0.5 }
    /// Metro and buses have stopped for the night, and the panel says so in a line of its own.
    var morningOnly: Bool { morningLeads && !options.isEmpty }
    private var morningLeads = false
    /// The whole panel changes its height, and every button in it its place.
    func panelMoved() { lastMove = Date() }
    private func arrangeShown() {
        let ranked = options.map { option in
            SteadyOrder.Entry(id: option.id, kind: option.rides.map(\.route.id).joined(separator: ">") + (option.cycles ? "#bike" : ""))
        }
        let next = ranksNext ? ranked : SteadyOrder.arrange(ranked, after: shownOrder)
        ranksNext = next.isEmpty
        guard next != shownOrder else { return }
        if SteadyOrder.moved(from: shownOrder, to: next) { lastMove = Date() }
        shownOrder = next
    }
    @Published private(set) var selectedID: String?
    @Published private(set) var planning = false
    @Published private(set) var checkingWalks = false { didSet { if checkingWalks { awaitingVerdict = true } } }
    /// A comparison is under way whose result has not been put on the large card yet.
    private var awaitingVerdict = false
    /// A verified pool can still rank to no usable options (for example after
    /// service ends). Never leave the completed route sheet blank in that case.
    var emptyOptionsMessage: String? {
        guard destination != nil, options.isEmpty, !planning, !checkingWalks else { return nil }
        return message ?? "這趟行程暫無可用方案，可更換出發地或查看其他交通方式。"
    }
    @Published private(set) var message: String?
    private var timetableMissing = false
    @Published private(set) var started = false
    @Published private(set) var stepIndex = 0
    /// When a trip by train has to leave the door: the train's time less the way there, seven minutes for
    /// each earlier wait and five on the platform.
    nonisolated private static func setsOut(_ trip: TransitTrip) -> Date? {
        guard let index = trip.trainIndexes.first, let run = trip.rides[index].train else { return nil }
        let walking: Double = trip.planningWalkSeconds.prefix(index + 1).reduce(0, +)
        let riding: Double = trip.rideSeconds.prefix(index).reduce(0, +)
        return run.departure.addingTimeInterval(-(walking + riding + Double(index) * 420 + 300))
    }
    /// A complete navigation transition, delivered after all of its state has changed.
    var onNavigationChange: (() -> Void)?
    @Published private(set) var mapRevision = 0
    @Published private(set) var recentPlaces: [TravelPlace] = []
    private let network = TripNetwork()
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var directions: [MKDirections] = []
    private var receivedSnapshot = TransitSnapshot()
    private let scheduledSnapshot = TransitSnapshot()
    /// A trip planned for later has no observed bus to rely on; only timetables and headways count.
    private var latestSnapshot: TransitSnapshot { scheduledDeparture == nil ? receivedSnapshot : scheduledSnapshot }
    /// Set for 「明天下午三點出發」: the same planning, ranked on that day's timetables and headways.
    @Published private(set) var scheduledDeparture: Date?
    /// The time every timing in this plan is measured from.
    func clock(_ date: Date) -> Date {
#if DEBUG
        if let fixtureClock { return fixtureClock }
#endif
        return scheduledDeparture ?? date
    }
#if DEBUG
    /// A fixed scenario is compared at the same moment as its cards are timed.
    var fixtureClock: Date?
#endif
    /// 「三點前到台大」: the departure is moved until the recommended route arrives a few minutes early.
    @Published private(set) var arrivalDeadline: Date?
    func schedule(_ departure: Date?, arriveBy deadline: Date? = nil) {
        // Within a few minutes it is simply now, with live buses.
        arrivalDeadline = deadline.flatMap { $0.timeIntervalSinceNow > 10 * 60 ? $0 : nil }
        if let arrivalDeadline {
            // A first guess; alignToDeadline() corrects it from the routes found.
            let guess = arrivalDeadline.addingTimeInterval(-45 * 60)
            scheduledDeparture = max(Date().addingTimeInterval(6 * 60), Date(timeIntervalSince1970: floor(guess.timeIntervalSince1970 / 60) * 60))
        } else {
            scheduledDeparture = departure.flatMap { $0.timeIntervalSinceNow > 5 * 60 ? $0 : nil }
        }
        durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true)
    }
    /// Timetable waits jump at each departure, so a few corrections, each to the whole minute.
    private func alignToDeadline() {
        guard let deadline = arrivalDeadline, var departure = scheduledDeparture else { return }
        let earliest = Date().addingTimeInterval(6 * 60)
        // A train leaves when it leaves: the plan is to set out in time for the earliest one offered.
        let trains = verifiedPool.filter { $0.verified && $0.walkIssue == nil && $0.trip?.trainFamily != nil }
        if !trains.isEmpty, trains.count == verifiedPool.count || recommendations(at: departure).first?.trip?.trainFamily != nil {
            if let leave = trains.compactMap({ duration($0, at: departure)?.leaveBy($0.rides) }).min() {
                departure = max(earliest, Date(timeIntervalSince1970: floor(leave.timeIntervalSince1970 / 60) * 60))
                scheduledDeparture = departure
                // The way to the station has its own waits, which move with the minute.
                for _ in 0..<5 where departure > earliest && trains.contains(where: { unavailableBoarding($0) != nil }) {
                    departure = max(earliest, departure.addingTimeInterval(-180)); scheduledDeparture = departure
                }
                durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true)
            }
            return
        }
        for _ in 0..<5 {
            guard let best = recommendations(at: departure).first, let timing = duration(best, at: departure) else { return }
            let shift = deadline.addingTimeInterval(-5 * 60).timeIntervalSince(departure.addingTimeInterval(timing.totalSeconds))
            if abs(shift) < 90 { return }
            let next = max(earliest, Date(timeIntervalSince1970: floor((departure.timeIntervalSince1970 + shift) / 60) * 60))
            if next == departure { return }
            departure = next; scheduledDeparture = next; durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true)
        }
    }
    /// When the shown route is expected to arrive, from the planned departure.
    var expectedArrival: Date? {
        guard let option = selected ?? options.first, let timing = duration(option, at: Date()) else { return nil }
        return timing.referenceDate.addingTimeInterval(timing.totalSeconds)
    }
    private var preferences = LiveSettings.Planning()
    private var lastMetadata: TransitMetadata?
    /// Adds the timetables of the cities a trip touches to the catalog it is planned with.
    var addingCities: ((TransitMetadata, _ from: Coordinate, _ to: Coordinate) async -> TransitMetadata)?
    private var selectionConfirmed = false
    /// The rider tapped this route. A card only retained because it appeared first may still
    /// give way to a clearly better route found later.
    private(set) var selectionChosen = false
    /// A way of travelling the rider asked for in 用一句話規劃 (e.g. 騎單車): routes made only of
    /// it are listed first. Cleared when the trip is finished.
    var preferredMode = AssistantTravelMode.any
    /// 「不要搭公車」, 「只搭捷運」, 「避開紅線」: routes that break them are left out while others exist.
    var constraints = TripConstraints() { didSet { if constraints != oldValue { durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true) } } }
    /// No route kept the constraints, so the usual ones are shown with a note.
    @Published private(set) var constraintsUnmet = false
    /// A rider who asked to cycle gets a whole-trip YouBike route up to 20 km; otherwise rides stay
    /// within the usual limit (5 km), beyond which public transport is normally the better offer.
    /// Why no whole-trip YouBike route can be offered for a rider who asked to cycle, or nil when
    /// one is listed or may still appear (its streets are still being checked).
    func wholeTripBikeIssue(at date: Date = Date()) -> String? {
        guard preferredMode == .cycling, let origin, let destination, !options.contains(where: \.bikeOnly) else { return nil }
        guard let availability = bikeAvailability else { return AppText.text("YouBike 即時車位尚未載入。") }
        let limits = wholeTripBikePreferences
        let distance = origin.coordinate.distance(to: destination.coordinate)
        if distance > limits.bikeMaximumRideMeters {
            return AppText.text("距離超過 %@ 公里，不適合全程騎 YouBike。", "\(Int(limits.bikeMaximumRideMeters / 1000))")
        }
        if distance < limits.bikeMinimumRideMeters { return AppText.text("距離很近，走路就能到。") }
        func usable(_ point: Coordinate, renting: Bool) -> Bool {
            bikeNetwork.stations(near: point, radius: limits.bikeAccessMeters, limit: 40).contains { station in
                guard let dock = availability.dock(station.id, at: date), dock.active else { return false }
                return Double(renting ? dock.rentable : dock.returnable) >= (renting ? limits.bikeMinimumBikes : limits.bikeMinimumDocks)
            }
        }
        let meters = "\(Int(limits.bikeAccessMeters))"
        if !usable(origin.coordinate, renting: true) { return AppText.text("出發地 %@ 公尺內沒有可借的 YouBike。", meters) }
        if !usable(destination.coordinate, renting: false) { return AppText.text("目的地 %@ 公尺內沒有可還車的 YouBike 站。", meters) }
        return nil
    }
    private var wholeTripBikePreferences: LiveSettings.Planning {
        guard preferredMode == .cycling else { return preferences }
        var value = preferences
        value.bikeMaximumRideMeters = max(value.bikeMaximumRideMeters, 20_000)
        return value
    }
    private var forecast = VehicleArrivalForecast()
    private struct CachedDuration {
        let bucket: Int
        let walks: [Double?]
        let from: [Coordinate]
        let to: [Coordinate]
        let riding: [Double]
        let cycling: Double
        let station: Double
        let handling: Double
        let value: JourneyDuration
    }
    private var durationCache: [String: CachedDuration] = [:]
    /// The vehicles coming to each boarding stop at one moment: asked many times while one option's
    /// time is worked out (each ride's wait looks at every ride), and scanning the city's buses each time.
    private var departuresCache: [String: [BoardingDeparture]] = [:]
    private var verifiedPool: [JourneyOption] = []
#if DEBUG
    private var testRejections: [String] = []
    /// Why a planned route is not on offer, for the usability runs.
    var testPool: [String] {
        verifiedPool.map { option in
            option.id + " " + (option.walkIssue ?? unavailableBoarding(option).map { "\($0.route) \($0.status)" } ?? duration(option, at: JourneyDuration.previewDate(Date())).map { String(Int($0.totalSeconds)) } ?? "untimed")
        } + testRejections.map { "rejected " + $0 }
    }
#endif
    private var walkingCache: [String: (leg: WalkingLeg, date: Date)] = [:]
    // Briefly share unavailable endpoints across combinations, while allowing a
    // transient failure to recover. A new explicit search always tries them again.
    private var unavailableStreets: [String: (leg: WalkingLeg, date: Date)] = [:]
    private var walkingRequests: [String: (id: UUID, task: Task<WalkingLeg, Error>)] = [:]
    private var primaryStreetKeys = Set<String>()
    private var hadTemporaryStreetFailure = false
    private var planBegan = 0.0
    /// Milliseconds from the start of the current plan to each stage, for the timing state the usability tests read.
    private(set) var timeline: [String: Int] = [:]
    private func mark(_ stage: String) {
        if timeline[stage] == nil { timeline[stage] = Int((ProcessInfo.processInfo.systemUptime - planBegan) * 1000) }
    }
    private var recordedFirstChoice = false
    @Published private(set) var optionLabels: [String: String] = [:]
    @Published private(set) var optionReasons: [String: String] = [:]
    @Published private(set) var comparisonChanged = false
    /// A route found to be better than the one on the large card, with the one thing it gains.
    struct BetterRoute: Equatable { let id: String, gain: String }
    /// The rider chose another route before this one was recommended: it is pointed out, never switched to.
    @Published private(set) var better: BetterRoute?
    /// Nobody had touched a route yet, so this one has just taken the large card.
    @Published private(set) var promoted: BetterRoute?
    private var lastPromotion = Date.distantPast
#if DEBUG
    /// Every change of the large card nobody had touched, for a check that looks after it has happened.
    private(set) var promotions: [[String: String]] = []
#endif
    /// A finger already on its way down was aimed at the card that has just left.
    var justPromoted: Bool { Date().timeIntervalSince(lastPromotion) < 0.6 }
    /// What was recommended when the rider chose; picking something else then was deliberate.
    private var seenRecommendation: String?
    private var alertedRoutes = Set<String>()
    /// True once for each route, so two close routes trading places do not keep tapping the rider.
    func shouldAlert(_ route: BetterRoute) -> Bool { alertedRoutes.insert(route.id).inserted }
    func finishPromotion(_ route: BetterRoute) { if promoted == route { promoted = nil } }
    private func measured(_ option: JourneyOption, at date: Date) -> JourneyChoice? {
        guard let timing = duration(option, at: date) else { return nil }
        return JourneyChoice(id: option.id, group: option.taxiOnly ? "taxi" : "", elapsed: timing.totalSeconds,
            walking: timing.onFootSeconds, waiting: timing.waitingOnTheWay,
            transfers: max(0,option.rides.count-1), rentals: option.walks.filter { $0.bike != nil }.count,
            unknownWaits: timing.unknownWaits, fare: option.trainFare, expense: option.expense(at: clock(date)), hailed: option.hailed, idle: timing.idleSeconds)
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
        var found: BetterRoute?
        if !started, comparisonChanged, !checkingWalks, best?.id != seenRecommendation, let selected { found = news(over: selected) }
        if better != found { better = found }
    }
    @Published private(set) var alternativeTransitSeconds: Double?
    private var alternativeTransitUpdatedAt = Date.distantPast
    var freshAlternativeTransitSeconds: Double? {
        Date().timeIntervalSince(alternativeTransitUpdatedAt) <= 120 ? alternativeTransitSeconds : nil
    }
    private var alternativeTask: Task<Void, Never>?
    private var evaluatingRemainingJourney = false
    @Published private(set) var walkingProgress: WalkingProgress?
    @Published private(set) var walkingLegIndex: Int?
    @Published private(set) var walkingRecalculating = false
    @Published private(set) var walkingRouteUnavailable = false
    @Published private(set) var walkingRevision = 0
    @Published private(set) var walkingRouteRevision = 0
    private var walkingTask: Task<Void, Never>?
    private var walkingRequest: MKDirections?
    private var walkingGeneration = UUID()
    private var lastWalkingRequestAt = Date.distantPast

    // MARK: A ride in a taxi or an Uber

    /// Where a ride by car stands. The rider says so, or the phone's own movement does.
    enum CarRide: Equatable { case notCalled, called, aboard }
    @Published private(set) var carRide = CarRide.notCalled
    @Published private(set) var drivingProgress: DrivingProgress?
    /// The leg the rider got out of at its station, with the train still to board.
    @Published private(set) var leftCar: Int?
    /// The leg as it was planned, for a step back.
    private var plannedDrive: (index: Int, leg: WalkingLeg)?
    private var lastDrivingRequestAt = Date.distantPast
    /// Set by the app: whether a trip from this origin can be set out on now.
    var startsElsewhere: @MainActor () -> Bool = { false }
    /// The trip has just begun with the call for a car: the map takes over from the route list.
    var onCarStarted: (@MainActor (Int) -> Void)?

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
    private var lastDrivingFix: (coordinate: Coordinate, accuracy: Double, timestamp: Date)?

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

    /// The same for the walk to the destination. Before the first place on it is known, nobody has arrived
    /// at the end of a long walk either.
    func stillWalkingToDestination(at index: Int) -> Bool {
        guard walkingLegIndex == index, walkingProgress?.hasConfirmedProgress == true else {
            return started && selected?.walks.indices.contains(index) == true && (selected?.walks[index].distance ?? 0) > 150
        }
        return stillWalking(at: index)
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
        if brief { return AppText.text("還有 %@", distanceLabel(WalkingTurn.shownMeters(progress.remainingDistance))) }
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


    init() {
        if let data = UserDefaults.standard.data(forKey: "journeyRecentPlaces"),
           let places = try? JSONDecoder().decode([TravelPlace].self, from: data) { recentPlaces = places }
    }
    var selected: JourneyOption? { options.first { $0.id == selectedID } }
    /// The step under way is driven, not walked.
    var driving: Bool {
        guard case .walk(let index) = currentStep, leftCar != index, let walks = selected?.walks, walks.indices.contains(index) else { return false }
        return walks[index].drives
    }
    func removeRecentPlace(_ id: String) {
        recentPlaces.removeAll { $0.id == id }
        if let data = try? JSONEncoder().encode(recentPlaces) { UserDefaults.standard.set(data, forKey: "journeyRecentPlaces") }
    }
    /// Keep the compact carousel readable while the full list retains other useful tradeoffs.
    var featuredOptions: [JourneyOption] {
        var result = Array(options.prefix(5))
        if let selected, !result.contains(where: { $0.id == selected.id }) {
            if result.count == 5 { result.removeLast() }
            result.append(selected)
        }
        return result
    }
    /// Every station an offered trip would rent a bike from.
    var plannedPickupStations: [BikeStation] {
        var seen = Set<String>()
        return options.flatMap { $0.walks.compactMap { $0.bike?.pickup } }.filter { seen.insert($0.id).inserted }
    }
    /// True while the chosen trip rides a YouBike, or while one is still among the choices,
    /// so counts stay fresh exactly as long as they are needed.
    var cyclingInPlan: Bool { selected.map(\.cycles) ?? options.contains(where: \.cycles) }
    /// The ridden part of each leg on the map, drawn apart from the walked parts.
    var bikeCoordinates: [[Coordinate]] {
        guard let option = selected else { return [] }
        let legs: [WalkingLeg]
        if started, case .walk(let index) = currentStep, option.walks.indices.contains(index) { legs = [option.walks[index]] }
        else if started { legs = [] }
        else { legs = option.walks }
        return legs.compactMap { $0.bike }.map(\.ride).filter { $0.count >= 2 }
    }
    /// The driven roads on the map: a line of their own, not the dots of a walk.
    var carCoordinates: [[Coordinate]] {
        guard let option = selected else { return [] }
        if started {
            guard let index = carLeg else { return [] }
            return [walkingCoordinates(at: index)].filter { $0.count >= 2 }
        }
        return option.walks.filter(\.drives).map(\.coordinates).filter { $0.count >= 2 }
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
    private func heldSeconds(_ option: JourneyOption, at date: Date, riding: [Double]? = nil) -> Double {
        guard let trip = option.trip, option.walks.count == trip.rides.count + 1 else { return 0 }
        return TripRanking.heldSeconds(trip, at: date, walkingDurations: option.walks.map(\.duration), ridingDurations: riding)
    }
    /// Counted from when the rider sets out, `held` seconds after `date`.
    private func boardingDepartures(_ rides: [TransitRide], at asked: Date, held: Double = 0) -> [[BoardingDeparture]] {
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
    private func contextualTrip(_ option: JourneyOption, at date: Date, riding: [Double]? = nil) -> TransitTrip? {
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
    private func connectionStarts(_ option: JourneyOption, at suppliedDate: Date) -> [Double] {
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
    private func supplyRisk(_ option: JourneyOption, at suppliedDate: Date) -> Double {
        let date = clock(suppliedDate)
        guard option.cycles else { return 0 }
        let starts = connectionStarts(option, at: date)
        return option.walks.enumerated().reduce(0) { result, item in
            guard let bike = item.element.bike else { return result }
            return result + BikeRouting.supplyPenalty(bike.connection, availability: bikeAvailability,
                pickupAfter: starts.indices.contains(item.offset) ? starts[item.offset] : 0, at: date)
        }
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
    private func recommendations(at suppliedDate: Date) -> [JourneyOption] {
        let date = clock(JourneyDuration.previewDate(suppliedDate))
        let usable = verifiedPool.filter { $0.verified && $0.walkIssue == nil && unavailableBoarding($0) == nil }
        // Nobody is sent out at midnight to wait at a stop until morning, when a trip of the morning gets there too.
        let stranded = Set(TripRanking.stranding(usable.compactMap { option in duration(option, at: date).map { (option.id, $0) } }))
        let valid = usable.filter { !stranded.contains($0.id) }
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
                trunk: option.coaches.first?.route.parentID, corridor: option.trip?.corridorID, ending: option.trip?.endingID,
                lines: option.trip?.linesID.map { $0 + "|bikes:" + legs }, drives: option.walks.contains(where: \.drives), hailed: option.hailed, idle: timing.idleSeconds))
        }
        let byID = Dictionary(uniqueKeysWithValues: valid.map { ($0.id, $0) })
        var ranked = JourneyChoiceRanking.recommended(metrics).compactMap { byID[$0] }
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
    private func labels(for result: [JourneyOption], recommendedOption: JourneyOption?, at date: Date) -> [String: String] {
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
    private func publishRecommendations() {
        // The screen stalled up to a second while planning; work on the main thread that takes long is
        // recorded with how long, so the next diagnostics show which step it was.
        let began = ProcessInfo.processInfo.systemUptime
        defer { Self.recordSlow("publish", since: began) }
        alignToDeadline()
        let date = JourneyDuration.previewDate(Date())
        if !started { rollTrains(at: date) }
        let ranked = recommendations(at: date)
        // The first usable card is kept steady under the reader's finger, but not at any cost:
        // an 88-minute bus must not stay on top of a 39-minute route found seconds later.
        // Once everything has been compared, the recommendation takes the card however small its lead,
        // unless the rider has picked a route. Never while navigating: the active route is their commitment.
        let settled = awaitingVerdict && !checkingWalks && !planning
        if settled { awaitingVerdict = false }
        let retained = !started && selectionConfirmed && !selectionChosen ? selected : nil
        if let current = retained, let best = ranked.first, best.id != current.id {
            if settled { selectionConfirmed = false }
            else if let shown = duration(current, at: date), let faster = duration(best, at: date),
                    JourneyRevisionPolicy.shouldOffer(current: shown.totalSeconds, alternative: faster.totalSeconds, currentUsable: true) {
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
        morningLeads = (result.first { !$0.taxiOnly } ?? result.first).flatMap { duration($0, at: date) }.map { $0.morningSeconds > 0 } ?? false
        options = result; optionLabels = labels(for: result, recommendedOption: ranked.first, at: date)
        let comparisons = result.compactMap { measured($0, at: date) }
        // The recommendation says why it leads; every other route says what it gains and what it
        // costs against the recommendation (「快 2 分，要借還 YouBike」), as a rider would weigh them.
        let lead = comparisons.first { $0.id == ranked.first?.id }
        optionReasons = Dictionary(uniqueKeysWithValues: comparisons.compactMap { choice in
            if let lead, choice.id != lead.id {
                return JourneyChoiceRanking.tradeoff(for: choice, versus: lead).map { (choice.id, $0) }
            }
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
            selectionConfirmed = false; selectionChosen = false; ranksNext = true; publishRecommendations()
            // Asking for the recommendation is choosing it: later updates do not swap it again.
            if let selected { select(selected) }
        } else if let metadata = lastMetadata { plan(metadata: metadata) }
    }
    private func startAlternativeTransit(from: Coordinate, to: Coordinate, token: UUID) {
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
    var steps: [JourneyStep] {
        guard let option = selected else { return [] }
        if option.walkingOnly { return [.walk(0)] }
        return option.rides.indices.flatMap { [JourneyStep.walk($0), .ride($0)] } + [.walk(option.walks.count - 1)]
    }
    var currentStep: JourneyStep? { steps.indices.contains(stepIndex) ? steps[stepIndex] : nil }
    /// Waiting is the default state; the rider confirms boarding rather than the GPS guessing it.
    var boardingRideIndex: Int? {
        guard let option = selected, !option.rides.isEmpty else { return nil }
        if !started { return 0 }
        // In the car the train is not waited for yet, and 「已上車」 would mean the car.
        if case .walk(let index) = currentStep, option.rides.indices.contains(index), carLeg == nil { return index }
        return nil
    }
    var activeRide: TransitRide? {
        guard let option = selected else { return nil }
        if let index = boardingRideIndex { return option.rides[index] }
        if case .ride(let index) = currentStep { return option.rides[index] }
        if let index = carLeg, option.rides.indices.contains(index) { return option.rides[index] }
        return nil
    }
    func updateSnapshot(_ snapshot: TransitSnapshot, forecast: VehicleArrivalForecast = .init()) {
        let began = ProcessInfo.processInfo.systemUptime
        defer { Self.recordSlow("snapshot", since: began) }
        durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true)
        receivedSnapshot = snapshot; self.forecast = forecast
        // Refresh the order without changing an inspected route or its map camera.
        if !started, !planning, !checkingWalks, !verifiedPool.isEmpty {
            let date = JourneyDuration.previewDate(Date())
            rollTrains(at: date)
            let fresh = recommendations(at: date)
            var orderedIDs = fresh.map(\.id)
            if selectionConfirmed, let selectedID, !orderedIDs.contains(selectedID) { orderedIDs.append(selectedID) }
            let updatedLabels = labels(for: options, recommendedOption: fresh.first, at: date)
            if orderedIDs != options.map(\.id) || updatedLabels != optionLabels { publishRecommendations() }
        }
    }
    func updateSettings(_ settings: LiveSettings) {
        durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true); preferences = settings.planning
        if !started, !verifiedPool.isEmpty { publishRecommendations() }
    }
    private var bikeNetwork = BikeNetwork.empty
    private var bikeAvailability: BikeAvailability?
    private func entrance(_ stop: BusStop, toward point: Coordinate, metadata: TransitMetadata) -> Coordinate {
        metadata.nearestExit(stationID: stop.stationID, to: point)?.coordinate ?? stop.coordinate
    }
    private var pickupTask: Task<Void, Never>?
    private var pickupGeneration = UUID()
    @Published var changingBikeStation = false
    @Published var bikeStationUpdateMessage: String?
    func updateBikes(network: BikeNetwork, availability: BikeAvailability?) {
        bikeNetwork = network; bikeAvailability = availability
        if !started, !verifiedPool.isEmpty { publishRecommendations() }
        discoverBikeConnections()
    }
    private var bikeRefinementTask: Task<Void, Never>?
    private var attemptedBikeConnections = Set<String>()
    private var connectionBases: [String: JourneyOption] = [:]
    private var integratedSearchHasSupply = false
    private var lastIntegratedBikeSearch = Date.distantPast
    private var lastIntegratedSupplyAt = Date.distantPast
    private var stationRefinements: [String: Date] = [:]
    /// Set by the interface fixture where the station a rider is heading to runs out: the
    /// offered stations stay as they are, so the warning and the manual switch can be checked
    /// instead of being replaced by a quietly refined choice or a newly found whole-trip ride
    /// from another station (which reuses the same option id).
    var holdsBikeStations = false
    private func bikeChoiceKey(_ option: JourneyOption) -> String {
        option.id + "|" + option.walks.enumerated().compactMap { index, leg in
            leg.bike.map { "\(index):\($0.pickup.id):\($0.dropoff.id)" }
        }.joined(separator: "|")
    }
    /// Offer the first checked connection promptly, then verify several station pairs for
    /// the leading choices. Every alternative is ranked as a whole journey, including
    /// which departure its changed access/transfer can actually catch.
    private func refineLeadingStations(token: UUID) async {
        guard !holdsBikeStations else { return }
        let leading = recommendations(at: Date()).filter(\.cycles).prefix(2)
        for original in leading {
            guard !Task.isCancelled, token == generation, !started else { return }
            let key = bikeChoiceKey(original)
            if let date = stationRefinements[key], Date().timeIntervalSince(date) < 180 { continue }
            stationRefinements[key] = Date()
            var variants = [original]
            for index in original.walks.indices where original.walks[index].bike != nil {
                let leg = original.walks[index]
                let pairs = original.trip == nil
                    ? BikeRouting.connections(from:leg.from,to:leg.to,network:bikeNetwork,availability:bikeAvailability,preferences:preferences,limit:3)
                    : BikeRouting.feederConnections(from:leg.from,to:leg.to,network:bikeNetwork,availability:bikeAvailability,preferences:preferences,limit:3)
                var checked: [WalkingLeg] = [leg]
                for pair in pairs where BikeRouting.pairID(pair) != leg.bike.map({ BikeRouting.pairID($0.connection) }) {
                    guard !Task.isCancelled, token == generation, !started else { return }
                    if let result = try? await verifyPair(leg, connection: pair), result.verified { checked.append(result) }
                }
                var expanded: [JourneyOption] = []
                for variant in variants { for checkedLeg in checked {
                    var walks = variant.walks; walks[index] = checkedLeg
                    let connections = Dictionary(uniqueKeysWithValues: walks.enumerated().compactMap { index, leg in
                        leg.bike.map { (index, $0.connection) }
                    })
                    let trip = variant.trip?.withBikeConnections(connections)
                    let id = trip?.id ?? "youbike:" + connections.keys.sorted().map { BikeRouting.pairID(connections[$0]!) }.joined(separator: "|")
                    expanded.append(JourneyOption(id: id, trip: trip, walks: walks))
                } }
                let unique = Dictionary(expanded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                guard !Task.isCancelled, token == generation, !started else { return }
                for option in unique.values where supplyRisk(option, at: Date()).isFinite {
                    verifiedPool.removeAll { $0.id == option.id }; verifiedPool.append(option)
                }
                publishRecommendations()
                let offered = Set(recommendations(at: Date()).map(\.id))
                variants = Array(unique.values.filter { offered.contains($0.id) }.prefix(3))
                if variants.isEmpty { variants = [original] }
            }
        }
    }
    /// Pull freshly possible bike choices between verification batches. A feed arriving
    /// mid-search must not wait for every ordinary boarding platform to finish first.
    private func takeBikeConnections(limit: Int) -> [JourneyOption] {
        guard preferences.bikeRouting else { return [] }
        // A rider who asked to cycle always gets the whole-trip ride checked, even after transit
        // feeder rides have used the comparison budget; it used to never be tried on long trips.
        var priority: [JourneyOption] = []
        if preferredMode == .cycling, let whole = wholeTripBikeChoice(),
           attemptedBikeConnections.insert(bikeChoiceKey(whole)).inserted { priority = [whole] }
        guard attemptedBikeConnections.count < limit else { return priority }
        var choices = integratedSearchHasSupply ? [] : bikeConnections(for: Array(connectionBases.values), at: Date())
        if let whole = wholeTripBikeChoice(), !attemptedBikeConnections.contains(bikeChoiceKey(whole)) { choices.append(whole) }
        let reserved = Array(choices.prefix(limit - attemptedBikeConnections.count))
        attemptedBikeConnections.formUnion(reserved.map(bikeChoiceKey))
        return priority + reserved
    }
    /// Riding YouBike all the way, when stations with bikes and docks are near both ends.
    private func wholeTripBikeChoice() -> JourneyOption? {
        guard preferences.bikeRouting, let origin, let destination,
              let whole = BikeRouting.connection(from: origin.coordinate, to: destination.coordinate,
                  network: bikeNetwork, availability: bikeAvailability, preferences: wholeTripBikePreferences) else { return nil }
        var leg = WalkingLeg(from: origin.coordinate, to: destination.coordinate); leg.bike = BikeLeg(whole)
        return JourneyOption(id: "youbike", trip: nil, walks: [leg])
    }
    /// One ordinary route and one cycling alternative share each batch. Later walking
    /// platforms cannot monopolize the queue; at most two routes are verified at once.
    private func verifyConnections(_ ordinary: [JourneyOption], cycling initial: [JourneyOption] = [], limit: Int = 12,
                                   discoverBikes: Bool = true, token: UUID) async {
        var walking = ordinary, cycling = initial
        while !Task.isCancelled, token == generation {
            if discoverBikes { cycling.append(contentsOf: takeBikeConnections(limit: limit)) }
            var batch: [JourneyOption] = []
            let batchLimit = verifiedPool.isEmpty ? 1 : 2
            if !walking.isEmpty { batch.append(walking.removeFirst()) }
            if batch.count < batchLimit, !cycling.isEmpty { batch.append(cycling.removeFirst()) }
            while batch.count < batchLimit, !walking.isEmpty { batch.append(walking.removeFirst()) }
            while batch.count < batchLimit, !cycling.isEmpty { batch.append(cycling.removeFirst()) }
            guard !batch.isEmpty else { return }
            var serviceInterrupted = false
            await withTaskGroup(of: JourneyOption?.self) { group in
                for choice in batch { group.addTask { [weak self] in try? await self?.enrich(choice) } }
                for await result in group {
                    guard token == self.generation, !Task.isCancelled, let result else { continue }
                    if result.walks.contains(where: \.temporaryStreetFailure) { serviceInterrupted = true }
                    if result.trip?.variant.isEmpty == true { self.connectionBases[result.id] = result }
                    if result.verified, result.walkIssue == nil {
                        if !self.recordedFirstChoice {
                            self.recordedFirstChoice = true; self.mark("first_choice_ms")
                            JourneyDiagnostics.shared.record("first_choice_ms=\(Int((ProcessInfo.processInfo.systemUptime-self.planBegan)*1000))")
                        }
                        self.verifiedPool.removeAll { $0.id == result.id }
                        self.verifiedPool.append(result); self.message = nil
                        // Publish as soon as either half is ready, not after the slower half.
                        self.publishRecommendations()
                    }
                }
            }
            // An outage is shared by the provider, not unique to a platform.
            // Stop the batch and let the bounded recovery pass handle it instead
            // of immediately sending the same failing access leg for every option.
            if serviceInterrupted { return }
        }
    }
    /// Compare single and combined access, transfer and egress connections. An indoor
    /// platform change is never turned into a street bike ride. Verification remains bounded.
    private func bikeConnections(for choices: [JourneyOption], at suppliedDate: Date) -> [JourneyOption] {
        let date = clock(suppliedDate)
        var candidates: [(choice: JourneyOption, score: Double, gain: Double)] = []
        var seen = Set<String>()
        for base in choices where !base.cycles && !base.hailed {
            guard let trip = base.trip else { continue }
            let originalDurations = trip.planningWalkSeconds.enumerated().map { i, seconds in base.walks.indices.contains(i) ? base.walks[i].duration ?? seconds : seconds }
            let original = TripRanking.assessment(trip, estimates: latestSnapshot.estimates, at: date,
                preferences: preferences, walkingDurations: originalDurations.map { Optional($0) })
            var links: [(index: Int, connection: BikeConnection, gain: Double)] = []
            for index in base.walks.indices where !base.walks[index].internalTransfer {
                let leg = base.walks[index]
                guard let connection = BikeRouting.feederConnections(from: leg.from, to: leg.to, network: bikeNetwork,
                    availability: bikeAvailability, preferences: preferences, at: date, limit:1).first else { continue }
                let walk = leg.duration.map { max(0, $0 - leg.stationSeconds) } ?? BikeRouting.walkingSeconds(leg.from.distance(to: leg.to))
                let gain = walk - connection.totalSeconds
                guard gain > 0 else { continue }
                links.append((index, connection, gain))
            }
            guard !links.isEmpty else { continue }
            // At most five street connections for four transit rides, so the subsets are
            // cheap to enumerate; road queries are reserved for the best distinct choices.
            for mask in 1..<(1 << min(links.count, 5)) {
                let chosen = links.indices.filter { mask & (1 << $0) != 0 }
                let indices = chosen.map { links[$0].index }
                let name: String
                if indices == [0] { name = "youbike-access" }
                else if indices == [base.walks.count - 1] { name = "youbike-finish" }
                else { name = "youbike-legs-" + indices.map(String.init).joined(separator: "-") }
                let variant = trip.asVariant(name)
                guard seen.insert(variant.id).inserted else { continue }
                var walks = base.walks
                var predicted = originalDurations
                var cycling = 0.0, gain = 0.0
                for slot in chosen {
                    let item = links[slot], leg = base.walks[item.index]
                    var replacement = WalkingLeg(from: leg.from, to: leg.to,
                        stationSeconds: leg.stationSeconds, stationAccess: leg.stationAccess)
                    replacement.bike = BikeLeg(item.connection); walks[item.index] = replacement
                    predicted[item.index] = item.connection.totalSeconds + leg.stationSeconds
                    cycling += item.connection.rideSeconds + item.connection.handlingSeconds; gain += item.gain
                }
                let assessment = TripRanking.assessment(variant, estimates: latestSnapshot.estimates, at: date,
                    preferences: preferences, walkingDurations: predicted.map { Optional($0) }, cyclingSeconds: cycling,
                    rentalCount: chosen.count)
                // A short local saving can catch a departure that walking would miss.
                guard !assessment.unavailable,
                      gain >= preferences.bikeWalkGainSeconds || assessment.elapsedSeconds <= original.elapsedSeconds - preferences.bikeWalkGainSeconds else { continue }
                let choice = JourneyOption(id: variant.id, trip: variant, walks: walks)
                guard !attemptedBikeConnections.contains(bikeChoiceKey(choice)) else { continue }
                candidates.append((choice, assessment.score, gain))
            }
        }
        candidates.sort {
            if $0.score != $1.score { return $0.score < $1.score }
            return $0.gain == $1.gain ? $0.choice.id < $1.choice.id : $0.gain > $1.gain
        }
        // Preserve two alternatives per transit chain until their actual streets are checked.
        var families: [String: Int] = [:], result: [JourneyOption] = []
        for item in candidates {
            let family = item.choice.trip!.familyID
            guard families[family, default: 0] < 2 else { continue }
            families[family, default: 0] += 1; result.append(item.choice)
            if result.count == 8 { break }
        }
        return result
    }
    private var searchedBikeGateways = false
    /// Search independently reachable rail corridors at each end, instead of assuming
    /// that the closest dock towards the destination opens the best transit route.
    private func bikeGatewayProbes(at suppliedDate: Date) -> [(Coordinate, Coordinate)] {
        let date = clock(suppliedDate)
        guard !searchedBikeGateways, preferences.bikeRouting, bikeAvailability != nil,
              let origin, let destination, let metadata = lastMetadata,
              origin.coordinate.distance(to: destination.coordinate) >= 2_000 else { return [] }
        func gateways(_ point: Coordinate, other: Coordinate, access: Bool) -> [Coordinate] {
            var candidates: [(coordinate: Coordinate, corridor: String, score: Double)] = []
            for station in metadata.metro.stations {
                let entrance = metadata.metro.nearestExit(stationID: station.id, to: point)?.coordinate ?? station.coordinate
                let distance = point.distance(to: entrance)
                guard distance > preferences.expandedWalkMeters, distance <= min(TransitBikePolicy.maximumFeederMeters, preferences.bikeMaximumRideMeters) else { continue }
                let from = access ? point : entrance, to = access ? entrance : point
                guard let connection = BikeRouting.feederConnections(from: from, to: to, network: bikeNetwork,
                    availability: bikeAvailability, preferences: preferences, at: date,limit:1).first else { continue }
                let corridor = metadata.metro.line(of: station)?.id ?? station.id
                candidates.append((entrance, corridor, connection.totalSeconds + entrance.distance(to: other) / 8))
            }
            candidates.sort { $0.score == $1.score ? $0.corridor < $1.corridor : $0.score < $1.score }
            var lines = Set<String>(), result: [Coordinate] = []
            for candidate in candidates where lines.insert(candidate.corridor).inserted {
                result.append(candidate.coordinate); if result.count == 2 { break }
            }
            // Preserve the bus-only gateway when no rail corridor is reachable by bike.
            if result.isEmpty, access,
               let station = BikeRouting.gateway(from: point, to: other, network: bikeNetwork,
                   availability: bikeAvailability, preferences: TransitBikePolicy.feederPreferences(preferences), at: date),
               !BikeRouting.feederConnections(from: point, to: station.coordinate, network: bikeNetwork,
                   availability: bikeAvailability, preferences: preferences, at: date,limit:1).isEmpty {
                result.append(station.coordinate)
            }
            return result
        }
        let starts = gateways(origin.coordinate, other: destination.coordinate, access: true)
        let ends = gateways(destination.coordinate, other: origin.coordinate, access: false)
        var probes = starts.map { ($0, destination.coordinate) } + ends.map { (origin.coordinate, $0) }
        for start in starts { for end in ends { probes.append((start, end)) } }
        var seen = Set<String>()
        return probes.filter { from, to in seen.insert("\(from.latitude):\(from.longitude):\(to.latitude):\(to.longitude)").inserted }
    }
    /// Late counts and new bike-reachable corridors are verified without clearing the
    /// inspected route. An explicitly started journey cancels all remaining work.
    private func discoverBikeConnections() {
        guard !holdsBikeStations, !started, !planning, !checkingWalks, bikeRefinementTask == nil else { return }
        let shouldSearch = bikeAvailability != nil && lastMetadata != nil && origin != nil && destination != nil &&
            RegionCatalog.shared.sharedRegion(origin!.coordinate, destination!.coordinate) != nil &&
            (!integratedSearchHasSupply || (bikeAvailability?.receivedAt ?? .distantPast) > lastIntegratedSupplyAt ||
                Date().timeIntervalSince(lastIntegratedBikeSearch) >= 60)
        let candidates = takeBikeConnections(limit: 12)
        guard !candidates.isEmpty || shouldSearch else { return }
        checkingWalks = true; message = nil
        let token = generation
        bikeRefinementTask = Task { [weak self] in
            guard let self else { return }
            await self.verifyConnections([], cycling: candidates, token: token)
            if shouldSearch, let metadata = self.lastMetadata, let origin = self.origin, let destination = self.destination {
                self.lastIntegratedBikeSearch = Date()
                let supply = self.bikeAvailability
                self.lastIntegratedSupplyAt = supply?.receivedAt ?? .distantPast
                let routes = await self.network.options(metadata: metadata, from: origin.coordinate, to: destination.coordinate,
                    preferences: self.preferences, estimates: self.latestSnapshot.estimates, at: self.clock(Date()),
                    bikeNetwork: self.bikeNetwork, bikeAvailability: supply)
                guard !Task.isCancelled, token == self.generation else { return }
                self.integratedSearchHasSupply = true
                let budget = JourneySearchBudget(distance: origin.coordinate.distance(to: destination.coordinate), cycling: true)
                let known = Set(self.verifiedPool.map(\.id))
                let pending = routes.filter { !known.contains($0.id) }.prefix(budget.verification).map {
                    self.option($0, metadata: metadata, origin: origin, destination: destination)
                }
                for choice in pending where self.connectionBases[choice.id] == nil { self.connectionBases[choice.id] = choice }
                let cycling = pending.filter(\.cycles)
                self.attemptedBikeConnections.formUnion(cycling.map(self.bikeChoiceKey))
                await self.verifyConnections(pending.filter { !$0.cycles }, cycling: cycling,
                    limit: budget.verification, token: token)
            } else {
                await self.verifyConnections([], limit: 24, token: token)
            }
            guard !Task.isCancelled, token == self.generation else { return }
            await self.refineLeadingStations(token: token)
            guard !Task.isCancelled, token == self.generation else { return }
            self.checkingWalks = false; self.bikeRefinementTask = nil
            self.publishRecommendations()
        }
    }
    /// A YouBike station this trip is counting on that can no longer be counted on, with the
    /// nearest station that can take its place. Checked only while that end is still ahead.
    enum BikeAlert: Equatable {
        case noBikes(BikeStation, replacement: BikeStation?)
        case noDocks(BikeStation, replacement: BikeStation?)
        var station: BikeStation {
            switch self { case .noBikes(let station, _), .noDocks(let station, _): return station }
        }
        var replacement: BikeStation? {
            switch self { case .noBikes(_, let station), .noDocks(_, let station): return station }
        }
        /// True when the rider still has to find a bike, false when they have to return one.
        var renting: Bool { if case .noBikes = self { return true }; return false }
    }
    /// A trip may rent again after transit. Past rental stations must not hide or replace
    /// the upcoming connection's stations, or interrupt a completed rental.
    var upcomingBikeLegIndex: Int? {
        guard let option = selected else { return nil }
        return option.walks.indices.first { option.walks[$0].bike != nil && (!started || $0 * 2 >= stepIndex) }
    }
    var bikeAlert: BikeAlert? {
        guard let option = selected, let index = upcomingBikeLegIndex, let bike = option.walks[index].bike else { return nil }
        let legStep = steps.firstIndex(of: .walk(index))
        let passed = started && (legStep ?? .max) < stepIndex
        guard !passed else { return nil }
        let phase = started && legStep == stepIndex ? cyclingPhase(at: index) : .toPickup
        guard phase != .fromDropoff else { return nil }
        let date = Date()
        func replacement(_ station: BikeStation, renting: Bool) -> BikeStation? {
            BikeRouting.replacement(for: station, network: bikeNetwork, availability: bikeAvailability,
                                    renting: renting, preferences: preferences, at: date)
        }
        if phase == .toPickup, !BikeRouting.stillUsable(bike.pickup, availability: bikeAvailability, renting: true, preferences: preferences, at: date) {
            return .noBikes(bike.pickup, replacement: replacement(bike.pickup, renting: true))
        }
        if !BikeRouting.stillUsable(bike.dropoff, availability: bikeAvailability, renting: false, preferences: preferences, at: date) {
            return .noDocks(bike.dropoff, replacement: replacement(bike.dropoff, renting: false))
        }
        return nil
    }
    /// Moves one end of the cycling leg to another station and re-checks the streets for it,
    /// keeping the rest of the trip as it is.
    func moveBikeStation(to station: BikeStation, renting: Bool) {
        guard let option = selected, let index = upcomingBikeLegIndex, var bike = option.walks[index].bike,
              options.contains(where: { $0.id == option.id }) else { return }
        if renting { bike.pickup = station; bike.bikes = bikeAvailability?.dock(station.id)?.rentable ?? 0 }
        else { bike.dropoff = station; bike.docks = bikeAvailability?.dock(station.id)?.returnable ?? 0 }
        var leg = option.walks[index]
        // Keep the confirmed trip visible until the replacement has a complete route.
        leg.bike = bike
        let id = option.id, token = generation
        pickupTask?.cancel()
        let request = UUID(); pickupGeneration = request
        let step = stepIndex
        changingBikeStation = true; bikeStationUpdateMessage = nil
        pickupTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.pickupGeneration == request { self.changingBikeStation = false } }
            let updated = try? await self.cycle(leg, compareStations: false)
            guard !Task.isCancelled, token == self.generation, request == self.pickupGeneration,
                  self.selectedID == id, self.stepIndex == step,
                  let slot = self.options.firstIndex(where: { $0.id == id }) else { return }
            guard let updated, updated.verified,
                  BikeRouting.stillUsable(station, availability: self.bikeAvailability, renting: renting,
                                         preferences: self.preferences) else {
                self.bikeStationUpdateMessage = "保留原行程，請稍後再試"
                return
            }
            self.options[slot].walks[index] = updated
            if let verified = self.verifiedPool.firstIndex(where: { $0.id == id }) {
                self.verifiedPool[verified].walks[index] = updated
            }
            self.endWalkingGuidance()
            self.walkingRevision += 1; self.walkingRouteRevision += 1; self.mapRevision += 1
            Haptics.stage()
        }
    }
    /// The ride a saved trip would start with now, for the Home Screen widget. Walks are the
    /// planning estimates; nothing here touches the trip on screen.
    enum FirstLeg { case ride(TransitRide, walk: Double), walk }
    func firstRide(metadata: TransitMetadata, from: Coordinate, to: Coordinate,
                   preferences: LiveSettings.Planning) async -> FirstLeg? {
        // From one region to another the choice lies between trains and coaches: that is the plan the rider made in the app.
        guard RegionCatalog.shared.sharedRegion(from, to) != nil else { return nil }
        let metadata = await addingCities?(metadata, from, to) ?? metadata
        let estimates = latestSnapshot.estimates, forecast = self.forecast
        let trips = await network.options(metadata: metadata, from: from, to: to, preferences: preferences, estimates: estimates)
        let date = Date()
        let riding = Dictionary(uniqueKeysWithValues: trips.map { trip in
            (trip.id, forecast.plannedRidingEstimates(trip, metadata: metadata, estimates: estimates,
                walkingDurations: [], preferences: preferences, at: date).map(\.seconds))
        })
        guard let best = TripRanking.recommended(trips, estimates: estimates, at: date, preferences: preferences,
                                                 limit: 1, ridingDurations: riding).first,
              let ride = best.rides.first else { return trips.isEmpty && from.distance(to: to) <= 1500 ? .walk : nil }
        return .ride(ride, walk: best.planningWalkSeconds.first ?? 0)
    }
    var arrived: Bool { started && stepIndex >= steps.count }
    var mapCoordinates: [Coordinate] {
        guard let option = selected else { return [] }
        if arrived { return destination.map { [$0.coordinate] } ?? [] }
        guard started, let currentStep else { return option.coordinates }
        switch currentStep {
        case .walk(let index):
            let leg = option.walks[index]
            if leftCar == index { return option.rides.indices.contains(index) ? [leg.to, option.rides[index].boarding.coordinate] : [leg.to] }
            return leg.coordinates.isEmpty ? [leg.from, leg.to] : leg.coordinates
        case .ride(let index):
            let ride = option.rides[index]
            return ride.coordinates.isEmpty ? ride.stops.map(\.coordinate) : ride.coordinates
        }
    }
    func useLocation(_ coordinate: Coordinate?, metadata: TransitMetadata) {
        usingLocation = true
        origin = coordinate.map { TravelPlace(name: "目前位置", address: "", coordinate: $0) }
        if destination != nil { plan(metadata: metadata) }
    }
    func locationArrived(_ coordinate: Coordinate, metadata: TransitMetadata) {
        guard usingLocation, !started, origin == nil else { return }
        useLocation(coordinate, metadata: metadata)
    }
    func setOrigin(_ place: TravelPlace, metadata: TransitMetadata) {
        origin = place; usingLocation = false
        if destination != nil { plan(metadata: metadata) }
    }
    func setDestination(_ place: TravelPlace, metadata: TransitMetadata, currentLocation: Coordinate?) {
        destination = place
        if usingLocation { origin = currentLocation.map { TravelPlace(name: "目前位置", address: "", coordinate: $0) } }
        recentPlaces = [place] + Array(recentPlaces.filter { $0.id != place.id }.prefix(5))
        if let data = try? JSONEncoder().encode(recentPlaces) { UserDefaults.standard.set(data, forKey: "journeyRecentPlaces") }
        plan(metadata: metadata)
    }
    func option(_ trip: TransitTrip, metadata: TransitMetadata, origin: TravelPlace, destination: TravelPlace) -> JourneyOption {
        func entrance(_ stop: BusStop, toward point: Coordinate) -> Coordinate {
            metadata.nearestExit(stationID: stop.stationID, to: point)?.coordinate ?? stop.coordinate
        }
        let first = trip.rides[0], last = trip.rides.last!
        let firstExit = metadata.nearestExit(stationID: first.boarding.stationID, to: origin.coordinate)
        var walks = [WalkingLeg(from: origin.coordinate, to: entrance(first.boarding, toward: origin.coordinate),
            stationSeconds: first.boardingAccessSeconds, stationAccess: firstExit.map(StationAccess.entering))]
        for index in trip.rides.indices.dropFirst() {
            let a = trip.rides[index - 1].alighting, b = trip.rides[index].boarding
            let transfer = metadata.metro.transfers.first { $0.from == a.stationID && $0.to == b.stationID }
            let internalTransfer = a.mode != .bus && b.mode != .bus &&
                (a.stationID == b.stationID || transfer?.external == false || (a.mode.isTrain && b.mode.isTrain))
            let officialSeconds = trip.transferSeconds.indices.contains(index - 1) ? trip.transferSeconds[index - 1] : 0
            if internalTransfer {
                walks.append(WalkingLeg(from: a.coordinate, to: b.coordinate, distance: 0, duration: officialSeconds,
                    instructions: [AppText.text("站內轉乘")], internalTransfer: true))
            } else {
                walks.append(WalkingLeg(from: entrance(a, toward: b.coordinate), to: entrance(b, toward: a.coordinate),
                    stationSeconds: trip.rides[index - 1].alightingAccessSeconds + trip.rides[index].boardingAccessSeconds,
                    stationAccess: b.mode.isTrain ? metadata.nearestExit(stationID: b.stationID, to: a.coordinate).map(StationAccess.entering).flatMap { $0.exit == nil ? nil : $0 }
                        // A pier is walked onto from the street: it has neither gates nor platforms.
                        : b.mode != .bus && b.mode != .ferry
                        ? metadata.nearestExit(stationID: b.stationID, to: a.coordinate).map(StationAccess.entering) ?? StationAccess(text: AppText.text("進站至月台"))
                        : a.mode != .bus ? metadata.nearestExit(stationID: a.stationID, to: b.coordinate).map(StationAccess.leaving) : nil,
                    minimumDuration: transfer?.seconds ?? 0))
            }
        }
        let lastExit = metadata.nearestExit(stationID: last.alighting.stationID, to: destination.coordinate)
        walks.append(WalkingLeg(from: entrance(last.alighting, toward: destination.coordinate), to: destination.coordinate,
            stationSeconds: last.alightingAccessSeconds, stationAccess: lastExit.map(StationAccess.leaving)))
        for index in Set([0, walks.count - 1]) where walks[index].from.distance(to: walks[index].to) < 300 {
            let leg = walks[index]
            walks[index].throughStation = metadata.rail.stations.contains {
                $0.coordinate.distance(to: leg.from) < 220 && $0.coordinate.distance(to: leg.to) < 220
            }
        }
        func exits(_ stop: BusStop, toward point: Coordinate) -> [(Coordinate, MetroExit?)] {
            let values = metadata.exits(stationID: stop.stationID).sorted {
                $0.coordinate.distance(to: point) < $1.coordinate.distance(to: point)
            }
            return values.isEmpty ? [(stop.coordinate, nil)] : values.prefix(3).map { ($0.coordinate, $0) }
        }
        // Compare real public entrances, rather than assuming the straight-line
        // closest door is also the shortest walk around the block.
        for index in walks.indices where !walks[index].internalTransfer {
            let starts: [(Coordinate, MetroExit?)] = index == 0 ? [(origin.coordinate, nil)] :
                exits(trip.rides[index - 1].alighting, toward: walks[index].to)
            let ends: [(Coordinate, MetroExit?)] = index == trip.rides.count ? [(destination.coordinate, nil)] :
                exits(trip.rides[index].boarding, toward: walks[index].from)
            var alternatives: [WalkingEntrance] = []
            for a in starts { for b in ends {
                guard a.0.distance(to: walks[index].from) > 1 || b.0.distance(to: walks[index].to) > 1 else { continue }
                let access = b.1.map(StationAccess.entering) ?? a.1.map(StationAccess.leaving)
                alternatives.append(.init(from: a.0, to: b.0, access: access))
            } }
            walks[index].entranceAlternatives = Array(alternatives.sorted {
                $0.from.distance(to: $0.to) < $1.from.distance(to: $1.to)
            }.prefix(2))
        }
        for index in trip.drives where walks.indices.contains(index) {
            walks[index].drives = true; walks[index].hailSeconds = TaxiRide.hailSeconds; walks[index].entranceAlternatives = []
        }
        for (index, connection) in trip.bikeConnections where walks.indices.contains(index) && !walks[index].internalTransfer {
            walks[index].bike = BikeLeg(connection); walks[index].drives = false; walks[index].hailSeconds = 0
        }
        let aligned = trip.withEndpointDistances(access: walks[0].from.distance(to: walks[0].to),
            egress: walks.last!.from.distance(to: walks.last!.to))
        return JourneyOption(id: aligned.id, trip: aligned, walks: walks)
    }
    /// All the way by taxi, where that is neither a walk nor a journey of hours.
    private static func taxi(from: Coordinate, to: Coordinate) -> JourneyOption? {
        guard TaxiRide.offered(from: from, to: to) else { return nil }
        var leg = WalkingLeg(from: from, to: to); leg.drives = true; leg.hailSeconds = TaxiRide.hailSeconds
        return JourneyOption(id: "taxi", trip: nil, walks: [leg])
    }
    /// Main-thread work over 100 ms, for the troubleshooting history.
    private static func recordSlow(_ step: String, since began: TimeInterval) {
        let milliseconds = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
        if milliseconds >= 100 { JourneyDiagnostics.shared.record("main_slow \(step) ms=\(milliseconds)") }
    }
    func plan(metadata: TransitMetadata) {
        defer { onNavigationChange?() }
        durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true)
        lastMetadata = metadata; selectionConfirmed = false; selectionChosen = false
        seenRecommendation = nil; alertedRoutes = []
        cancelRequests()
        hadTemporaryStreetFailure = false
        JourneyDiagnostics.shared.record("plan_start")
        planBegan = ProcessInfo.processInfo.systemUptime; recordedFirstChoice = false; optionReasons = [:]; timeline = [:]
        verifiedPool = []; optionLabels = [:]; alternativeTransitSeconds = nil; comparisonChanged = false
#if DEBUG
        testRejections = []
#endif
        attemptedBikeConnections = []; connectionBases = [:]; searchedBikeGateways = false
        integratedSearchHasSupply = false; lastIntegratedBikeSearch = .distantPast; lastIntegratedSupplyAt = .distantPast
        options = []; selectedID = nil; started = false; stepIndex = 0; message = nil; mapRevision += 1
        guard let origin, let destination else {
            message = "選擇出發地，才能找附近可搭的站牌。"; return
        }
        guard origin.coordinate.isInTaiwan, destination.coordinate.isInTaiwan else {
            message = "目前只規劃台灣本島的行程"; return
        }
        let local = RegionCatalog.shared.sharedRegion(origin.coordinate, destination.coordinate) != nil
        let byCoach = !local && RegionCatalog.shared.joinsByBus(origin.coordinate, destination.coordinate)
        guard !metadata.routes.isEmpty else { message = "路線資料載入後即可規劃。"; return }
        planning = true
        let token = generation
        let preferences = self.preferences
        let supply = bikeAvailability, bikes = bikeNetwork
        let budget = JourneySearchBudget(distance: origin.coordinate.distance(to: destination.coordinate), cycling: supply != nil)
        task = Task { [weak self] in
            guard let self, !Task.isCancelled, token == generation else { return }
            let metadata = await addingCities?(metadata, origin.coordinate, destination.coordinate) ?? metadata
            guard !Task.isCancelled, token == generation else { return }
            lastMetadata = metadata
            let observation = latestSnapshot.estimates, departure = clock(Date())
            let deadline = arrivalDeadline, scheduled = scheduledDeparture != nil
            // Within a city a train saves time only over some distance; between cities it is the way.
            let byTrain = !local || origin.coordinate.distance(to: destination.coordinate) >= 5_000
            let earliest = deadline == nil ? departure : max(Date().addingTimeInterval(360), departure.addingTimeInterval(-10 * 3_600))
            let from = origin.coordinate, to = destination.coordinate, network = self.network
            // Without the day's timetable nothing is known about its trains; that is not the same as there being none.
            timetableMissing = false
            let stream = AsyncStream<(trips: [TransitTrip], complete: Bool, leave: Date?)> { continuation in
                let search = Task {
                    var cityTrips: [TransitTrip] = []
                    if local {
                        let trips = await network.options(metadata: metadata, from: from, to: to,
                            preferences: preferences, estimates: observation, at: departure, bikeNetwork: bikes, bikeAvailability: supply,
                            onPreliminary: { continuation.yield(($0, false, nil)) })
                        cityTrips = trips
                        if !Task.isCancelled { continuation.yield((trips, true, nil)) }
                    }
                    if byTrain, !Task.isCancelled {
                        var trips: [TransitTrip]?
                        if let rail = await RailTimetableStore.shared.planner(network: metadata.rail, at: departure), !Task.isCancelled {
                            trips = await network.trains(rail, metadata: metadata, from: from, to: to, preferences: preferences,
                                estimates: observation, at: earliest, deadline: deadline, now: !scheduled)
                        } else if !Task.isCancelled { await self.missTimetable(token: token) }
                        if !Task.isCancelled, trips != nil || !local { continuation.yield((trips ?? [], true, trips?.compactMap(Self.setsOut).min())) }
                    }
                    // The coaches between cities come after the trains.
                    if byCoach, !Task.isCancelled {
                        func coaches(at date: Date) async -> [TransitTrip] {
                            await network.options(metadata: metadata, from: from, to: to, preferences: preferences, estimates: observation, at: date,
                                                  bikeNetwork: bikes, bikeAvailability: supply)
                        }
                        var trips = await coaches(at: departure), leave: Date?
                        // To arrive by a time, the first search says how long it takes and the second leaves that much earlier.
                        if let deadline, !Task.isCancelled,
                           let seconds = trips.map({ TripRanking.assessment($0, estimates: .init(), at: departure, preferences: preferences) }).filter({ !$0.unavailable }).map(\.elapsedSeconds).min() {
                            let start = max(Date().addingTimeInterval(360), deadline.addingTimeInterval(-seconds - 900))
                            leave = start; trips = await coaches(at: start)
                        }
                        if !Task.isCancelled { continuation.yield((trips, true, leave)) }
                    }
                    // Last, a taxi: to the metro where that saves enough, and all the way (added below).
                    if !Task.isCancelled { continuation.yield((await network.taxis(from: cityTrips, origin: from, destination: to, preferences: preferences, estimates: observation, at: departure), true, nil)) }
                    continuation.finish()
                }
                continuation.onTermination = { _ in search.cancel() }
            }
            var recoveryCandidates: [JourneyOption] = []
            var leaves: Date?
            for await (trips, complete, leave) in stream {
            guard !Task.isCancelled, token == generation else { return }
            mark(complete ? "planner_ms" : "preliminary_ms")
            integratedSearchHasSupply = supply != nil; lastIntegratedBikeSearch = Date(); lastIntegratedSupplyAt = supply?.receivedAt ?? .distantPast
            // Trains and coaches found for a time to arrive by decide when to set out.
            if deadline != nil, let leave {
                // City trips already share the set time; a train only moves it earlier.
                leaves = min(leave, (local ? scheduledDeparture : leaves) ?? leave)
                scheduledDeparture = max(Date().addingTimeInterval(360), leaves!)
                durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true)
            }
            let date = clock(Date())
            let observations = latestSnapshot.estimates, currentForecast = forecast
            let currentSnapshot = latestSnapshot, laterSnapshot = scheduledSnapshot
            let ordered = await Task.detached(priority: .userInitiated) {
                let departures = Dictionary(uniqueKeysWithValues: trips.map { trip in
                    let held = TripRanking.heldSeconds(trip, at: date)
                    return (trip.id, trip.rides.map { currentForecast.departures(for: $0, metadata: metadata, snapshot: held > 0 ? laterSnapshot : currentSnapshot, at: date.addingTimeInterval(held)) })
                })
                let initialRiding = Dictionary(uniqueKeysWithValues: trips.map { trip in
                    (trip.id, currentForecast.plannedRidingEstimates(trip, metadata: metadata, estimates: observations,
                        walkingDurations: [], preferences: preferences, at: date, departures: departures[trip.id] ?? []).map(\.seconds))
                })
                return TripRanking.recommended(trips, estimates: observations, at: date,
                    preferences: preferences, limit: budget.candidates, ridingDurations: initialRiding, diverse: false,
                    departureOptions: departures)
            }.value
            guard !Task.isCancelled, token == generation else { return }
            // Verify several families plus their alternative platforms, not just the three eventual rows.
            // Half of each batch is kept for routes that need no rental: a bicycle shortens nearly every
            // route, so by score alone its variants took every street check and the plain metro or bus
            // routes were never confirmed, and so never offered.
            var families = Set<String>()
            let distinct = ordered.filter { trip in
                families.insert(trip.familyID + "|" + trip.bikeConnections.keys.sorted().map(String.init).joined(separator: "-")).inserted
            }
            var selected = MultimodalPlanner.balanced(distinct, limit: min(12, budget.verification))
            let leading = Set(selected.map(\.id))
            selected += MultimodalPlanner.balanced(ordered.filter { !leading.contains($0.id) },
                                                   limit: max(0, budget.verification - selected.count))
            if !complete { selected = Array(selected.filter { $0.bikeConnections.isEmpty }.prefix(1)) }
            // Around the corner, the first answer is to walk, not a bus one stop down the road.
            let distance = origin.coordinate.distance(to: destination.coordinate), nearby = distance <= preferences.walkingOnlyMeters
            if nearby, !complete { selected = [] }
            else if selected.isEmpty, !complete { selected = Array(ordered.filter { $0.bikeConnections.count <= 1 }.prefix(1)) }
            let building = ProcessInfo.processInfo.systemUptime
            var pending = selected.filter { trip in !verifiedPool.contains { $0.id == trip.id } }
                .map { option($0, metadata: metadata, origin: origin, destination: destination) }
            Self.recordSlow("options count=\(pending.count)", since: building)
            connectionBases.merge(Dictionary(uniqueKeysWithValues: pending.map { ($0.id, $0) })) { _, new in new }
            // Out where a bus comes every two hours, walking may still be the quicker way.
            let quickest = complete && distance > 2_000 && distance <= WholeWalk.longest
                ? ordered.prefix(8).map { TripRanking.assessment($0, estimates: observations, at: date, preferences: preferences) }.filter { !$0.unavailable }.map(\.elapsedSeconds).min() : 0
            if complete || nearby, !verifiedPool.contains(where: { $0.walkingOnly }),
               WholeWalk.offered(meters: distance, nearby: preferences.walkingOnlyMeters, quickestRide: quickest) {
                pending.insert(JourneyOption(id: "walking", trip: nil,
                    walks: [WalkingLeg(from: origin.coordinate, to: destination.coordinate)]), at: 0)
            }
            if complete || preferredMode == .taxi, !verifiedPool.contains(where: \.taxiOnly), let taxi = Self.taxi(from: origin.coordinate, to: destination.coordinate) {
                pending.append(taxi)
            }
            if complete, preferredMode == .cycling, !verifiedPool.contains(where: \.bikeOnly),
               let whole = wholeTripBikeChoice(), attemptedBikeConnections.insert(bikeChoiceKey(whole)).inserted {
                pending.insert(whole, at: 0)
            }
            if options.isEmpty { options = Array(pending.prefix(3)); selectedID = nil }
            if !options.isEmpty { mark("listed_ms") }
            planning = false; checkingWalks = true
            recoveryCandidates.append(contentsOf: pending)
            if pending.isEmpty || hadTemporaryStreetFailure { continue }
            let cycling = pending.filter(\.cycles)
            attemptedBikeConnections.formUnion(cycling.map(bikeChoiceKey))
            if complete {
                // A quickly checked provisional bus must not spend the comparison
                // reserve before a much better rail or rail+cycling trip is checked.
                let contenders = primaryContenders(pending)
                contenders.forEach(reserveStreets)
                let ids = Set(contenders.map(\.id))
                await verifyConnections(contenders.filter { !$0.cycles }, cycling: contenders.filter(\.cycles),
                    limit: budget.verification, discoverBikes: false, token: token)
                guard token == generation, !Task.isCancelled else { return }
                if !hadTemporaryStreetFailure {
                    let remaining = pending.filter { !ids.contains($0.id) }
                    await verifyConnections(remaining.filter { !$0.cycles }, cycling: remaining.filter(\.cycles),
                        limit: budget.verification, token: token)
                }
            } else {
                await verifyConnections(pending.filter { !$0.cycles }, cycling: cycling,
                    limit: budget.verification, discoverBikes: false, token: token)
            }
            guard token == generation, !Task.isCancelled else { return }
            }
            guard token == generation, !Task.isCancelled else { return }
            planning = false
            var recoveryIDs = Set<String>()
            let pending = recoveryCandidates.filter { recoveryIDs.insert($0.id).inserted }
            let cycling = pending.filter(\.cycles)
            startAlternativeTransit(from: origin.coordinate, to: destination.coordinate, token: token)
            // A provider interruption is not a proof that every street connection
            // is absent. Retain confirmed legs and retry a small leading set once.
            if hadTemporaryStreetFailure {
                JourneyDiagnostics.shared.record("plan_recover_temporary_service")
                do { try await Task.sleep(for:.seconds(2)) } catch { return }
                guard token == generation, !Task.isCancelled else { return }
                let recovery = primaryContenders(pending.filter { candidate in !verifiedPool.contains { $0.id == candidate.id } })
                recovery.forEach(reserveStreets)
                await verifyConnections(recovery.filter { !$0.cycles }, cycling:recovery.filter(\.cycles),
                    limit:budget.verification,discoverBikes:false,token:token)
                guard token == generation, !Task.isCancelled else { return }
            }
            await refineLeadingEntrances(token: token)
            await refineLeadingStations(token: token)
            guard token == generation, !Task.isCancelled else { return }
            checkingWalks = false
            mark("checked_ms")
            publishRecommendations()
            if verifiedPool.isEmpty {
                message = timetableMissing ? "火車時刻表還沒下載到，請確認網路後再試一次。" : !local && recoveryCandidates.isEmpty ? "這段時間沒有查到合適的火車或客運，可以換個出發時間，或查看其他交通方式。" : "步行接駁暫時無法確認，請稍後重試或查看其他交通方式。"
                options = []; selectedID = nil
            }
            JourneyDiagnostics.shared.record("plan_end checked=\(verifiedPool.count) offered=\(options.count) temporary_service=\(hadTemporaryStreetFailure)")
            discoverBikeConnections()

        }
    }
    private func missTimetable(token: UUID) { if token == generation { timetableMissing = true } }
    func select(_ option: JourneyOption) {
        defer { onNavigationChange?() }
        // A row can still receive its tap while a fresh recommendation removes it
        // from the compact list. Resolve the checked choice and retain it before
        // changing selection; never leave selectedID pointing at an absent option.
        guard let current = verifiedPool.first(where: { $0.id == option.id }) ?? options.first(where: { $0.id == option.id }),
              current.verified, current.walkIssue == nil, unavailableBoarding(current) == nil else { return }
        if !options.contains(where: { $0.id == current.id }) { options.append(current) }
        selectionConfirmed = true; selectionChosen = true
        // Opening the steps of the route already on the card is not turning the better one down.
        if better == nil || selectedID != current.id {
            seenRecommendation = checkingWalks ? nil : options.first?.id
            better = nil
        }
        promoted = nil
        comparisonChanged = current.id != options.first?.id
        guard selectedID != current.id else { return }
        endWalkingGuidance()
        selectedID = current.id; started = false; stepIndex = 0; mapRevision += 1
        // Every caller is the rider choosing a card, page, row or a spoken option.
        Haptics.selection()
    }
    /// Once a usable card has appeared, later results may improve the list but cannot
    /// replace its Go button or map underneath the reader's finger.
    func retainVisiblePreview() {
        guard !started, let selected, selected.verified, selected.walkIssue == nil else { return }
        selectionConfirmed = true
    }
    private func enrich(_ option: JourneyOption, compareStations: Bool = false) async throws -> JourneyOption {
        var result = option
        var checked: [Int: WalkingLeg] = [:]
        // Reserve both street slots for the leading choice's two ends. A second
        // option no longer delays its first usable door-to-door result.
        if !option.cycles, verifiedPool.isEmpty {
            try await withThrowingTaskGroup(of: (Int, WalkingLeg).self) { group in
                for index in option.walks.indices.filter({ !option.walks[$0].internalTransfer }).prefix(2) {
                    group.addTask { [self] in (index, try await checkedWalk(option.walks[index])) }
                }
                for try await (index, leg) in group { checked[index] = leg }
            }
        }
        for index in option.walks.indices {
            try Task.checkCancellation()
            if option.walks[index].internalTransfer { continue }
            if option.walks[index].bike != nil {
                var leg = option.walks[index]
                let starts = connectionStarts(result, at: Date())
                leg.plannedStartAfter = starts.indices.contains(index) ? starts[index] : 0
                result.walks[index] = try await cycle(leg, compareStations: compareStations)
                if !result.walks[index].verified { break }
                continue
            }
            if let leg = checked[index] { result.walks[index] = leg }
            else { result.walks[index] = try await checkedWalk(option.walks[index]) }
            if !result.walks[index].verified { break }
        }
        let hasLongWalk = result.walks.enumerated().contains { index, leg in
            // On a cycling leg only the two walks count; the ride itself is meant to be long.
            if let bike = leg.bike { return max(bike.toPickupMeters, bike.fromDropoffMeters) > 900 }
            if leg.drives { return false }
            let transfer = index > 0 && index < result.walks.count - 1
            // One walk to or from a train hours long is worth more than one for a bus around the corner.
            let train = option.trip?.trainFamily != nil
            return (leg.distance ?? 0) > (option.walkingOnly ? 6_500 : transfer ? (train ? 1_200 : 600) : train ? 2_800 : 1_800)
        }
        if hasLongWalk { result.walkIssue = result.cycles ? "接駁步行過長" : "步行接駁過長" }
        if !result.verified { result.walkIssue = result.cycles ? "YouBike 路線待確認" : "步行接駁待確認" }
        if hasLongWalk || !result.verified {
#if DEBUG
            testRejections.append(option.id + " " + result.walks.map { ($0.internalTransfer ? "in" : $0.verified ? String(Int($0.distance ?? -1)) + "m" : $0.temporaryStreetFailure ? "busy" : "none") }.joined(separator: ","))
#endif
            JourneyDiagnostics.shared.record("choice_rejected long_walk=\(hasLongWalk) verified=\(result.verified) legs=\(result.walks.count)")
        }
        return result
    }
    func checkedWalk(_ leg: WalkingLeg) async throws -> WalkingLeg {
        func finish(_ path: WalkingLeg, requested: WalkingLeg) -> WalkingLeg {
            var result = path
            result.stationSeconds = requested.stationSeconds; result.stationAccess = requested.stationAccess
            result.minimumDuration = requested.minimumDuration; result.entranceAlternatives = requested.entranceAlternatives
            result.throughStation = requested.throughStation; result.hailSeconds = requested.hailSeconds
            let straight = requested.from.distance(to: requested.to)
            if requested.throughStation, let walked = path.distance, walked > max(600, straight * 3) {
                result.coordinates = [requested.from, requested.to]; result.road = nil; result.instructions = []; result.turns = []
                result.distance = straight * 1.3; result.duration = straight * 1.3 / 1.1
            }
            result.streetDuration = result.duration
            if let seconds = result.duration { result.duration = max(requested.minimumDuration, seconds + requested.stationSeconds + requested.hailSeconds) }
            return result
        }
        if leg.drives {
            var road = finish(try await walk(leg, transport: .automobile), requested: leg)
            // Whoever drives reads the road in their own map app; without one the usual pace still tells the time.
            if !road.verified, !road.temporaryStreetFailure {
                road = leg; road.distance = leg.from.distance(to: leg.to) * 1.35
                // That pace has the wait for the taxi in it already.
                road.streetDuration = max(60, TrainTripPlanner.driveSeconds(leg.from.distance(to: leg.to)) - TaxiRide.hailSeconds)
                road.duration = road.streetDuration! + leg.stationSeconds + leg.hailSeconds
            }
            road.drives = true; return road
        }
        let initial = finish(try await walk(leg), requested: leg)
        guard !initial.verified, !initial.temporaryStreetFailure else { return initial }
        for entry in leg.entranceAlternatives {
            try Task.checkCancellation()
            var candidate = leg; candidate.from = entry.from; candidate.to = entry.to
            candidate.stationAccess = entry.access; candidate.entranceAlternatives = []
            let result = finish(try await walk(candidate), requested: candidate)
            if result.verified || result.temporaryStreetFailure { return result }
        }
        return initial
    }
    private func refineLeadingEntrances(token: UUID) async {
        var remaining = 2
        for original in recommendations(at: Date()).prefix(2) {
            var candidate = original
            for index in original.walks.indices where original.walks[index].bike == nil {
                let leg = candidate.walks[index]
                for entry in leg.entranceAlternatives {
                    guard remaining > 0, !Task.isCancelled, token == generation, !started, !selectionConfirmed else { return }
                    remaining -= 1
                    var alternate = leg; alternate.from = entry.from; alternate.to = entry.to
                    alternate.stationAccess = entry.access; alternate.entranceAlternatives = []
                    guard let checked = try? await checkedWalk(alternate), !checked.temporaryStreetFailure else { return }
                    if checked.verified, (checked.duration ?? .infinity) + 15 < (candidate.walks[index].duration ?? .infinity) {
                        candidate.walks[index] = checked
                    }
                }
            }
            guard token == generation, !Task.isCancelled, !started, !selectionConfirmed else { return }
            if candidate.walks.map(\.to) != original.walks.map(\.to) || candidate.walks.map(\.from) != original.walks.map(\.from) {
                verifiedPool.removeAll { $0.id == candidate.id }; verifiedPool.append(candidate)
                publishRecommendations(); if selectedID == candidate.id { mapRevision += 1 }
            }
        }
    }
    /// Verifies a cycling leg: the walk to the station, the streets the bike will take, and the
    /// walk on from where it is returned. Never substitute pedestrian directions for cycling.
    private func cycle(_ leg: WalkingLeg, compareStations: Bool = true) async throws -> WalkingLeg {
#if DEBUG
        if let testCycle { return try await testCycle(leg) }
#endif
        guard let original = leg.bike else { return leg }
        var pairs = [original.connection]
        if compareStations {
            pairs += BikeRouting.connections(from: leg.from, to: leg.to, network: bikeNetwork,
                availability: bikeAvailability, preferences: preferences, limit: 3)
        }
        var seen = Set<String>(), best: WalkingLeg?, bestCost = Double.infinity
        var interrupted = false
        for pair in pairs where seen.insert(BikeRouting.pairID(pair)).inserted {
            try Task.checkCancellation()
            // A direct test of the provider can omit live supply. Offered journeys cannot.
            if !bikeNetwork.stations.isEmpty &&
                (!BikeRouting.confirmed(pair.pickup, availability: bikeAvailability, renting: true) ||
                 !BikeRouting.confirmed(pair.dropoff, availability: bikeAvailability, renting: false)) { continue }
            guard let result = try? await verifyPair(leg, connection: pair) else { continue }
            if result.temporaryStreetFailure { interrupted = true; break }
            guard result.verified, let bike = result.bike else { continue }
            let risk = bikeNetwork.stations.isEmpty ? 0 : BikeRouting.supplyPenalty(bike.connection,
                availability: bikeAvailability, pickupAfter: leg.plannedStartAfter)
            let cost = (result.duration ?? .infinity) + bike.walkingSeconds * max(0, preferences.walkingWeight - 1 + 0.35) + risk
            if cost < bestCost { best = result; bestCost = cost }
        }
        if let best { return best }
        var unresolved = leg; unresolved.duration = nil; unresolved.temporaryStreetFailure = interrupted; return unresolved
    }
    private func verifyPair(_ leg: WalkingLeg, connection: BikeConnection) async throws -> WalkingLeg {
        var bike = BikeLeg(connection), result = leg
        let access = try await walk(WalkingLeg(from: leg.from, to: bike.pickup.coordinate))
        guard access.verified else { result.duration = nil; result.temporaryStreetFailure = access.temporaryStreetFailure; return result }
        let street = try await walk(WalkingLeg(from: bike.pickup.coordinate, to: bike.dropoff.coordinate), transport: .cycling)
        guard street.verified else { result.duration = nil; result.temporaryStreetFailure = street.temporaryStreetFailure; return result }
        let egress = try await walk(WalkingLeg(from: bike.dropoff.coordinate, to: leg.to))
        guard egress.verified else { result.duration = nil; result.temporaryStreetFailure = egress.temporaryStreetFailure; return result }
        guard let accessSeconds = access.duration, let egressSeconds = egress.duration,
              let rideMeters = street.distance, let rideSeconds = street.duration, rideMeters > 0, rideSeconds > 0 else {
            result.duration = nil; return result
        }
        bike.toPickup = access.coordinates; bike.toPickupMeters = access.distance ?? leg.from.distance(to: bike.pickup.coordinate)
        bike.toPickupSeconds = accessSeconds; bike.ride = street.coordinates
        bike.rideMeters = rideMeters; bike.rideSeconds = rideSeconds
        bike.fromDropoff = egress.coordinates; bike.fromDropoffMeters = egress.distance ?? bike.dropoff.coordinate.distance(to: leg.to)
        bike.fromDropoffSeconds = egressSeconds
        result.bike = bike; result.coordinates = bike.coordinates
        result.road = RouteLine(coordinates: result.coordinates); result.distance = bike.totalMeters
        result.streetDuration = bike.totalSeconds; result.duration = bike.totalSeconds + leg.stationSeconds
        result.instructions = access.instructions + street.instructions + egress.instructions
        return result
    }
    /// Comparison remains integrated in one menu. These distinct contenders only
    /// decide which real streets to check first, before optional platform variants.
    private func primaryContenders(_ choices: [JourneyOption]) -> [JourneyOption] {
        let rail = choices.filter { $0.rides.contains { $0.route.mode != .bus } }
        var ids = Set<String>(), result: [JourneyOption] = []
        for choice in [choices.first, rail.first(where: { !$0.cycles }), rail.first(where: \.cycles),
                       choices.first(where: { !$0.rides.isEmpty && $0.rides.allSatisfy { $0.route.mode == .bus } })] {
            if let choice, ids.insert(choice.id).inserted { result.append(choice) }
            if result.count == 3 { break }
        }
        return result
    }
    private func streetKey(_ leg: WalkingLeg, transport: MKDirectionsTransportType) -> String {
        "\(transport.rawValue):\(leg.from.latitude):\(leg.from.longitude):\(leg.to.latitude):\(leg.to.longitude):\(AppLanguage.current.rawValue)"
    }
    private func reserveStreets(_ choice: JourneyOption) {
        guard !evaluatingRemainingJourney else { return }
        func reserve(_ from: Coordinate, _ to: Coordinate, _ mode: MKDirectionsTransportType = .walking) {
            primaryStreetKeys.insert(streetKey(WalkingLeg(from:from,to:to),transport:mode))
        }
        for leg in choice.walks where !leg.internalTransfer {
            if let bike = leg.bike {
                reserve(leg.from,bike.pickup.coordinate)
                reserve(bike.pickup.coordinate,bike.dropoff.coordinate,.cycling)
                reserve(bike.dropoff.coordinate,leg.to)
            } else {
                reserve(leg.from,leg.to,leg.drives ? .automobile : .walking)
                for entrance in leg.entranceAlternatives { reserve(entrance.from,entrance.to) }
            }
        }
    }
    private func walk(_ leg: WalkingLeg, guidance: Bool = false, transport: MKDirectionsTransportType = .walking) async throws -> WalkingLeg {
        let cacheKey = streetKey(leg, transport: transport)
        if guidance { return try await calculateStreet(leg, guidance: true, transport: transport) }
        if let cached = walkingCache[cacheKey], Date().timeIntervalSince(cached.date) < 900 { return cached.leg }
        if !changingBikeStation, let unavailable = unavailableStreets[cacheKey], Date().timeIntervalSince(unavailable.date) < 15 { return unavailable.leg }
        // A deliberate dock change has its own navigation reserve; it must not
        // inherit a background comparison that was deferred or briefly unavailable.
        if !changingBikeStation, let request = walkingRequests[cacheKey] { return try await request.task.value }
        let id = UUID()
        let task = Task { try await self.calculateStreet(leg, guidance: false, transport: transport) }
        walkingRequests[cacheKey] = (id, task)
        defer { if walkingRequests[cacheKey]?.id == id { walkingRequests[cacheKey] = nil } }
        let result = try await task.value
        try Task.checkCancellation()
        if result.verified {
            if walkingCache.count >= 512, let oldest = walkingCache.min(by: { $0.value.date < $1.value.date }) { walkingCache[oldest.key] = nil }
            walkingCache[cacheKey] = (result, Date())
        } else if !result.temporaryStreetFailure { unavailableStreets[cacheKey] = (result, Date()) }
        return result
    }
    private func calculateStreet(_ leg: WalkingLeg, guidance: Bool, transport: MKDirectionsTransportType) async throws -> WalkingLeg {
        let token = generation
#if DEBUG
        if let testStreet {
            do { return try await testStreet(leg,transport) }
            catch { return try streetFailure(leg,error:error,token:token) }
        }
#endif
        var result = leg
        if leg.from.distance(to: leg.to) < 1 {
            result.distance = 0; result.duration = 0; result.coordinates = [leg.from, leg.to]; result.road = RouteLine(coordinates: result.coordinates); return result
        }
        let request = MKDirections.Request()
        request.source = TravelPlace(name: "起點", address: "", coordinate: leg.from).mapItem
        request.destination = TravelPlace(name: "終點", address: "", coordinate: leg.to).mapItem
        request.transportType = transport
        request.requestsAlternateRoutes = true
        let operation = MKDirections(request: request); directions.append(operation)
        if guidance { walkingRequest = operation }
        defer { directions.removeAll { $0 === operation }; if walkingRequest === operation { walkingRequest = nil } }
        do {
            let ready = options.contains { canUse($0) }
            let primary = !evaluatingRemainingJourney && primaryStreetKeys.contains(streetKey(leg, transport: transport))
            let priority: DirectionsRequestGate.Priority = guidance || changingBikeStation ? .navigation :
                primary ? .firstChoice : evaluatingRemainingJourney || ready ? .alternatives : .firstChoice
            let response = try await DirectionsRequestGate.shared.calculate(operation, priority: priority)
            try Task.checkCancellation()
            for route in response.routes where route.polyline.pointCount > 0 {
                let first = route.polyline.points()[0].coordinate
                let last = route.polyline.points()[route.polyline.pointCount-1].coordinate
                let startGap = leg.from.distance(to:.init(latitude:first.latitude,longitude:first.longitude))
                let endGap = leg.to.distance(to:.init(latitude:last.latitude,longitude:last.longitude))
                let accepted = (transport == .cycling || route.transportType == transport) &&
                    PedestrianPath.leg(route,from:leg.from,to:leg.to,transport:transport) != nil
                JourneyDiagnostics.shared.record("street_response requested=\(transport.rawValue) returned=\(route.transportType.rawValue) points=\(route.polyline.pointCount) start_gap_m=\(startGap.isFinite ? Int(startGap.rounded()) : -1) end_gap_m=\(endGap.isFinite ? Int(endGap.rounded()) : -1) accepted=\(accepted)")
            }
            if response.routes.isEmpty { JourneyDiagnostics.shared.record("street_no_routes mode=\(transport.rawValue)") }
#if DEBUG
            if auditStreetDiagnostics {
                for route in response.routes where route.polyline.pointCount > 0 {
                    let first = route.polyline.points()[0].coordinate
                    let last = route.polyline.points()[max(0, route.polyline.pointCount - 1)].coordinate
                    let startGap = leg.from.distance(to: Coordinate(latitude: first.latitude, longitude: first.longitude))
                    let endGap = leg.to.distance(to: Coordinate(latitude: last.latitude, longitude: last.longitude))
                    print("STREET_RESPONSE mode=\(transport.rawValue) kind=\(route.transportType.rawValue) meters=\(route.distance) seconds=\(route.expectedTravelTime) startGap=\(startGap) endGap=\(endGap) anchored=\(PedestrianPath.leg(route, from: leg.from, to: leg.to, transport:transport) != nil)")
                }
            }
#endif
            // MapKit currently labels cycling responses/steps as automobile even when their
            // geometry, notices and ETA are bicycle-specific (verified against driving and
            // walking queries on the same station pair). The single-mode request is the source
            // of truth; never change a cycling request into a walking or driving fallback.
            if let path = response.routes.filter({ route in transport == .cycling || route.transportType == transport })
                .compactMap({ PedestrianPath.leg($0, from: leg.from, to: leg.to, transport:transport) })
                .min(by: { ($0.duration ?? .infinity) < ($1.duration ?? .infinity) }) { result = path }
        } catch {
#if DEBUG
            if auditStreetDiagnostics { print("STREET_ERROR mode=\(transport.rawValue) error=\(error)") }
#endif
            return try streetFailure(leg,error:error,token:token)
        }
        return result
    }
    private func streetFailure(_ leg: WalkingLeg, error: Error, token: UUID) throws -> WalkingLeg {
        try Task.checkCancellation()
        if error is CancellationError || error is DirectionsRequestGate.Deferred { throw error }
        let value = error as NSError
        let temporary = DirectionsRequestGate.isTemporary(error)
        JourneyDiagnostics.shared.record("street_error domain=\(value.domain) code=\(value.code) temporary=\(temporary)")
        if token == generation, temporary { hadTemporaryStreetFailure = true }
        var unresolved = leg; unresolved.temporaryStreetFailure = temporary
        // A failed request supplies no verified path or travel time.
        unresolved.duration = nil; unresolved.distance = nil; unresolved.coordinates = []; unresolved.road = nil
        return unresolved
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
        verifiedPool = []; connectionBases = [:]; attemptedBikeConnections = []; searchedBikeGateways = false; comparisonChanged = false; optionLabels = [:]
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
    static let missedTrainStatus = -9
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
    private func rollTrains(at date: Date) {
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
    private func cancelRequests() {
        primaryStreetKeys = []
        endWalkingGuidance()
        pickupTask?.cancel(); pickupTask = nil; pickupGeneration = UUID()
        changingBikeStation = false; bikeStationUpdateMessage = nil
        bikeRefinementTask?.cancel(); bikeRefinementTask = nil
        walkingRequests.values.forEach { $0.task.cancel() }; walkingRequests = [:]
        unavailableStreets = [:]
        task?.cancel(); task = nil; alternativeTask?.cancel(); alternativeTask = nil; directions.forEach { $0.cancel() }; directions = []
        generation = UUID(); planning = false; checkingWalks = false; awaitingVerdict = false
        better = nil; promoted = nil
    }

#if DEBUG
    var auditStreetDiagnostics = false
    var testCycle: ((WalkingLeg) async throws -> WalkingLeg)?
    var testStreet: ((WalkingLeg, MKDirectionsTransportType) async throws -> WalkingLeg)?
    func auditAgeStreetCache(_ seconds: Double) {
        walkingCache = walkingCache.mapValues { ($0.leg,$0.date.addingTimeInterval(-seconds)) }
    }
    func auditRefineStations() async { await refineLeadingStations(token: generation) }
    func auditRefineEntrances() async { await refineLeadingEntrances(token: generation) }
    func auditMetadata(_ metadata: TransitMetadata) { lastMetadata = metadata }
    func auditStreet(_ leg: WalkingLeg, cycling: Bool = false) async throws -> WalkingLeg {
        try await walk(leg, transport: cycling ? .cycling : .walking)
    }
    func auditVerifyConnections(_ choices: [JourneyOption]) async {
        connectionBases = Dictionary(uniqueKeysWithValues: choices.map { ($0.id, $0) })
        checkingWalks = true
        let token = generation
        await verifyConnections(choices, token: token)
        guard token == generation, !Task.isCancelled else { return }
        checkingWalks = false; publishRecommendations()
    }
    func auditVerifyAdditionalCorridors(_ choices: [JourneyOption]) async {
        for choice in choices where connectionBases[choice.id] == nil { connectionBases[choice.id] = choice }
        checkingWalks = true
        let token = generation
        await verifyConnections([], limit: 24, token: token)
        guard token == generation, !Task.isCancelled else { return }
        checkingWalks = false; publishRecommendations()
    }
    func verifyCyclingLegForTest(_ leg: WalkingLeg) async throws -> WalkingLeg { try await cycle(leg, compareStations: false) }
    /// Controlled inputs; tests still exercise production ranking and navigation methods.
    func auditLoadChoices(_ choices: [JourneyOption], from start: TravelPlace, to end: TravelPlace) {
        cancelRequests(); origin = start; destination = end; usingLocation = false
        started = false; stepIndex = 0; selectionConfirmed = false
        verifiedPool = choices; options = choices
        connectionBases = Dictionary(uniqueKeysWithValues: choices.filter { !$0.cycles }.map { ($0.id, $0) })
        publishRecommendations()
    }
    func auditEnrich(_ option: JourneyOption, metadata: TransitMetadata) async throws -> JourneyOption {
        lastMetadata = metadata
        return try await enrich(option)
    }
    func auditBikeConnections(_ choices: [JourneyOption], at date: Date = Date()) -> [JourneyOption] {
        bikeConnections(for: choices, at: date)
    }
    func auditBikeGatewayProbes(metadata: TransitMetadata, from: Coordinate, to: Coordinate) -> [(Coordinate, Coordinate)] {
        lastMetadata = metadata
        origin = TravelPlace(name:"出發",address:"",coordinate:from)
        destination = TravelPlace(name:"目的地",address:"",coordinate:to)
        return bikeGatewayProbes(at: Date())
    }
    /// A late verification result arriving after Go, without the generation guard of a search.
    func auditLoadAdditionalChoicesWhileNavigating(_ choices: [JourneyOption]) {
        verifiedPool.append(contentsOf: choices); publishRecommendations()
    }
    func auditVerifyAdditionalChoices(_ choices: [JourneyOption], delay: Double = 0.15) {
        checkingWalks = true
        let token = generation
        task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, token == self.generation, !Task.isCancelled else { return }
            self.verifiedPool.append(contentsOf: choices)
            self.checkingWalks = false
            self.publishRecommendations()
        }
    }

    /// Deterministic UI scenarios use actual planner routes and explicitly simulated walking.
    func prepareRouteChoicesPreview(_ trips: [TransitTrip], from start: TravelPlace, to end: TravelPlace) {
        cancelRequests(); origin = start; destination = end; usingLocation = false
        started = false; stepIndex = 0; selectionConfirmed = true
        options = trips.map { trip in
            var walks: [WalkingLeg] = []
            for index in 0...trip.rides.count {
                let from = index == 0 ? start.coordinate : trip.rides[index - 1].alighting.coordinate
                let to = index == trip.rides.count ? end.coordinate : trip.rides[index].boarding.coordinate
                let distance = trip.walkingDistances[index], duration = trip.planningWalkSeconds[index]
                var leg = WalkingLeg(from:from,to:to,coordinates:[from,to],distance:distance,duration:duration)
                leg.road = RouteLine(coordinates:leg.coordinates); walks.append(leg)
            }
            return JourneyOption(id:trip.id,trip:trip,walks:walks)
        }
        selectedID = options.first?.id; optionLabels = [:]; message = nil; mapRevision += 1
    }

    /// A taxi to the first metro and one all the way, beside the routes above, on simulated roads.
    func addTaxiPreview() {
        guard let start = origin?.coordinate, let end = destination?.coordinate, let rail = options.first(where: { $0.rides.first?.route.mode.isMetro == true }) else { return }
        func drive(_ from: Coordinate, _ to: Coordinate, distance: Double, seconds: Double) -> WalkingLeg {
            var leg = WalkingLeg(from: from, to: to, coordinates: [from, to], distance: distance, duration: seconds + TaxiRide.hailSeconds)
            leg.drives = true; leg.hailSeconds = TaxiRide.hailSeconds; leg.streetDuration = seconds; leg.road = RouteLine(coordinates: leg.coordinates)
            return leg
        }
        var trip = rail.trip!.asVariant("taxi-access"); trip.drives = [0]
        var walks = rail.walks; walks[0] = drive(start, walks[0].to, distance: 2_400, seconds: 420)
        let whole = drive(start, end, distance: start.distance(to: end) * 1.35, seconds: start.distance(to: end) * 1.35 / 6)
        options += [JourneyOption(id: trip.id, trip: trip, walks: walks), JourneyOption(id: "taxi", trip: nil, walks: [whole])]
        optionLabels = labels(for: options, recommendedOption: options.first, at: Date())
        mapRevision += 1
    }

    /// Deterministic cycling scenario: real stations and a real trip, with simulated street
    /// geometry, so the cycling interface can be checked without Apple's routing. Availability
    /// must already be injected with `updateBikes`.
    func prepareCyclingPreview(trip: TransitTrip?, from start: TravelPlace, to end: TravelPlace, bothEnds: Bool = false) {
        cancelRequests(); origin = start; destination = end; usingLocation = false
        started = false; stepIndex = 0; selectionConfirmed = true
        func cycling(_ connection: BikeConnection, from: Coordinate, to: Coordinate) -> WalkingLeg {
            var bike = BikeLeg(connection)
            bike.toPickup = [from, connection.pickup.coordinate]
            bike.ride = [connection.pickup.coordinate, connection.dropoff.coordinate]
            bike.fromDropoff = [connection.dropoff.coordinate, to]
            var leg = WalkingLeg(from: from, to: to, coordinates: bike.coordinates,
                                 distance: bike.totalMeters, duration: bike.totalSeconds)
            leg.road = RouteLine(coordinates: leg.coordinates)
            leg.streetDuration = bike.totalSeconds
            leg.bike = bike
            return leg
        }
        func walking(_ from: Coordinate, _ to: Coordinate) -> WalkingLeg {
            let meters = from.distance(to: to)
            var leg = WalkingLeg(from: from, to: to, coordinates: [from, to], distance: meters,
                                 duration: BikeRouting.walkingSeconds(meters))
            leg.road = RouteLine(coordinates: leg.coordinates)
            leg.streetDuration = leg.duration
            return leg
        }
        var result: [JourneyOption] = []
        if let whole = BikeRouting.connection(from: start.coordinate, to: end.coordinate, network: bikeNetwork,
                                              availability: bikeAvailability, preferences: preferences) {
            result.append(JourneyOption(id: "youbike", trip: nil,
                walks: [cycling(whole, from: start.coordinate, to: end.coordinate)]))
        }
        if let trip, let first = trip.rides.first, let last = trip.rides.last,
           let access = BikeRouting.connection(from: start.coordinate, to: first.boarding.coordinate,
                                               network: bikeNetwork, availability: bikeAvailability, preferences: preferences) {
            let variant = trip.asVariant("youbike-access")
            var walks = [cycling(access, from: start.coordinate, to: first.boarding.coordinate)]
            for index in trip.rides.indices.dropFirst() {
                walks.append(walking(trip.rides[index - 1].alighting.coordinate, trip.rides[index].boarding.coordinate))
            }
            walks.append(walking(last.alighting.coordinate, end.coordinate))
            result.append(JourneyOption(id: variant.id, trip: variant, walks: walks))
            if bothEnds, let egress = BikeRouting.connection(from: last.alighting.coordinate, to: end.coordinate,
                network: bikeNetwork, availability: bikeAvailability, preferences: preferences) {
                let combined = trip.asVariant("youbike-legs-0-\(walks.count - 1)")
                walks[walks.count - 1] = cycling(egress, from: last.alighting.coordinate, to: end.coordinate)
                result.insert(JourneyOption(id:combined.id,trip:combined,walks:walks),at:0)
            }
        }
        guard !result.isEmpty else { return }
        options = result; verifiedPool = result
        selectedID = result.first?.id
        optionLabels = Dictionary(uniqueKeysWithValues: result.map { ($0.id, $0.bikeOnly ? "騎 YouBike" : "YouBike 接駁") })
        message = nil; mapRevision += 1
    }

    /// A walk with two known corners: north 200 m, right for 300 m, left for 200 m.
    private func prepareTurnsPreview(from start: Coordinate) {
        func place(_ east: Double, _ north: Double) -> Coordinate {
            Coordinate(latitude: start.latitude + north / 111_320, longitude: start.longitude + east / (111_320 * cos(start.latitude * .pi / 180)))
        }
        let path = [start, place(0, 200), place(300, 200), place(300, 400)]
        var leg = WalkingLeg(from: start, to: path[3], coordinates: path, distance: 700, duration: 600)
        let road = RouteLine(coordinates: path)
        leg.road = road; leg.streetDuration = 600
        leg.turns = WalkingTurn.make([("右轉到長春路", path[1]), ("左轉到建國北路二段", path[2]), ("目的地在你的左側", path[3])], on: road)
        origin = TravelPlace(name: "目前位置", address: "", coordinate: start)
        destination = TravelPlace(name: "牛肉火鍋", address: "", coordinate: path[3], englishName: "Beef Hot Pot")
        let option = JourneyOption(id: "turns-interface-check", trip: nil, walks: [leg])
        options = [option]; selectedID = option.id; started = true; stepIndex = 0; mapRevision += 1
    }
    func prepareWalkingPreview() async {
        cancelRequests(); usingLocation = true
        let start = Coordinate.taipei, end = Coordinate(latitude: 25.0410, longitude: 121.5663)
        if ProcessInfo.processInfo.arguments.contains("--test-turns") { return prepareTurnsPreview(from: start) }
        origin = TravelPlace(name: "目前位置", address: "", coordinate: start)
        destination = TravelPlace(name: "市政府附近", address: "", coordinate: end, englishName: "Near City Hall")
        do {
            let leg = try await walk(WalkingLeg(from: start, to: end))
            guard leg.verified else { return }
            let option = JourneyOption(id: "walking-interface-check", trip: nil, walks: [leg])
            options = [option]; selectedID = option.id; started = true; stepIndex = 0; mapRevision += 1
        } catch { return }
    }

    func prepareBoardingPreview(_ trip: TransitTrip, started: Bool = true) {
        cancelRequests()
        guard let first = trip.rides.first, let last = trip.rides.last else { return }
        origin = TravelPlace(name: first.boarding.name, address: "", coordinate: first.boarding.coordinate, englishName: first.boarding.englishName)
        destination = TravelPlace(name: last.alighting.name, address: "", coordinate: last.alighting.coordinate, englishName: last.alighting.englishName)
        usingLocation = false; self.started = started; stepIndex = 0
        var walks = [WalkingLeg(from: first.boarding.coordinate, to: first.boarding.coordinate, distance: 0, duration: 0)]
        for index in trip.rides.indices.dropFirst() {
            let from = trip.rides[index - 1].alighting.coordinate, to = trip.rides[index].boarding.coordinate
            let distance = from.distance(to: to)
            walks.append(WalkingLeg(from: from, to: to, distance: distance, duration: distance / 1.2))
        }
        walks.append(WalkingLeg(from: last.alighting.coordinate, to: last.alighting.coordinate, distance: 0, duration: 0))
        if ProcessInfo.processInfo.arguments.contains("--preview-access-walk") {
            let board = first.boarding.coordinate
            let start = Coordinate(latitude:board.latitude-0.003,longitude:board.longitude)
            walks[0] = WalkingLeg(from:start,to:board,coordinates:[start,board],distance:start.distance(to:board),duration:300)
            origin = TravelPlace(name:"目前位置",address:"",coordinate:start,englishName:"Current location")
        }
        options = [JourneyOption(id: trip.id, trip: trip, walks: walks)]
        selectedID = trip.id; message = nil; mapRevision += 1
    }
#endif
}

extension TripConstraints {
    func allows(_ option: JourneyOption) -> Bool {
        if avoidBike, option.cycles { return false }
        for ride in option.rides {
            if avoidBus, ride.route.mode == .bus { return false }
            if avoidMetro, ride.route.mode.isMetro, ride.route.mode != .ferry { return false }
            if avoidRoutes.contains(where: { Self.route(ride.route.name, isCalled: $0) }) { return false }
        }
        return true
    }
}

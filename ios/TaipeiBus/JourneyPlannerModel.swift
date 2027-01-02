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
    /// Metres at the rider's own start or end that no mapped path covers; said in words, as the map's line there is only a direction.
    var offPathStart: Double = 0
    var offPathEnd: Double = 0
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
    /// The stop is a long way off, and no other bus or train goes there.
    var walksFar = false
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

actor TripNetwork {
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
    @Published var origin: TravelPlace?
    @Published var destination: TravelPlace?
    @Published var usingLocation = true
    @Published var options: [JourneyOption] = [] { didSet { arrangeShown() } }
    /// The same routes in the order on the screen. `options` leads with the recommendation at every moment; what
    /// the rider is reading or choosing from stays where it is.
    var shownOptions: [JourneyOption] {
        let known = Dictionary(options.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return shownOrder.compactMap { known[$0.id] }
    }
    private var shownOrder: [SteadyOrder.Entry] = []
    private var lastMove = Date.distantPast
    /// The next list may take the order of the ranking.
    var ranksNext = true
    /// Every route is laid out and being read, so not even a new recommendation moves them.
    var readingAll = false
    /// A row has just come to stand where another one was: the tap was meant for that one.
    var justMoved: Bool { justPromoted || Date().timeIntervalSince(lastMove) < 0.5 }
    /// Metro and buses have stopped for the night, and the panel says so in a line of its own.
    var morningOnly: Bool { morningLeads && !options.isEmpty }
    var morningLeads = false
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
    @Published var selectedID: String?
    @Published var planning = false
    @Published var checkingWalks = false { didSet { if checkingWalks { awaitingVerdict = true } } }
    /// A comparison is under way whose result has not been put on the large card yet.
    var awaitingVerdict = false
    /// The search on the screen has recommended a route, which then keeps its place against small differences.
    var verdictGiven = false
    /// A route that has just become the better one, and since when (`steadied`).
    var challenger: (id: String, since: Date)?
    /// What the last ranking compared: a route not among them is news, not one that wavers.
    var comparedRoutes = Set<String>()
    /// The routes whose first bus is about to leave, and what missing it would cost.
    var hastes: [String: TripRanking.Haste] = [:]
    var companionRides: (revision: UUID, rides: [String: [TransitRide]]) = (UUID(), [:])
    /// The listed routes that say so.
    var listedRushes = Set<String>()
    func rushes(among options: [JourneyOption]) -> Set<String> { Set(options.map(\.id).filter { hastes[$0]?.presses == true }) }
    /// A verified pool can still rank to no usable options (for example after
    /// service ends). Never leave the completed route sheet blank in that case.
    var emptyOptionsMessage: String? {
        guard destination != nil, options.isEmpty, !planning, !checkingWalks else { return nil }
        return message ?? "這趟行程暫無可用方案，可更換出發地或查看其他交通方式。"
    }
    @Published var message: String?
    var timetableMissing = false
    @Published var started = false
    @Published var stepIndex = 0 { didSet { stepBegan = Date() } }
    var stepBegan = Date()
    /// When a trip by train has to leave the door: the train's time less the way there, seven minutes for
    /// each earlier wait and five on the platform.
    nonisolated static func setsOut(_ trip: TransitTrip) -> Date? {
        guard let index = trip.trainIndexes.first, let run = trip.rides[index].train else { return nil }
        let walking: Double = trip.planningWalkSeconds.prefix(index + 1).reduce(0, +)
        let riding: Double = trip.rideSeconds.prefix(index).reduce(0, +)
        return run.departure.addingTimeInterval(-(walking + riding + Double(index) * 420 + 300))
    }
    /// A complete navigation transition, delivered after all of its state has changed.
    var onNavigationChange: (() -> Void)?
    @Published var mapRevision = 0
    @Published private(set) var recentPlaces: [TravelPlace] = []
    let network = TripNetwork()
    var task: Task<Void, Never>?
    var generation = UUID()
    var directions: [MKDirections] = []
    var receivedSnapshot = TransitSnapshot()
    let scheduledSnapshot = TransitSnapshot()
    /// A trip planned for later has no observed bus to rely on; only timetables and headways count.
    var latestSnapshot: TransitSnapshot { scheduledDeparture == nil ? receivedSnapshot : scheduledSnapshot }
    /// Set for 「明天下午三點出發」: the same planning, ranked on that day's timetables and headways.
    @Published var scheduledDeparture: Date?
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
    @Published var arrivalDeadline: Date?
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
    func alignToDeadline() {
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
        return timing.arrival
    }
    var preferences = LiveSettings.Planning()
    var lastMetadata: TransitMetadata?
    /// Adds the timetables of the cities a trip touches to the catalog it is planned with.
    var addingCities: ((TransitMetadata, _ from: Coordinate, _ to: Coordinate) async -> TransitMetadata)?
    var selectionConfirmed = false
    /// The rider tapped this route. A card only retained because it appeared first may still
    /// give way to a clearly better route found later.
    var selectionChosen = false
    /// A way of travelling the rider asked for in 用一句話規劃 (e.g. 騎單車): routes made only of
    /// it are listed first. Cleared when the trip is finished.
    var preferredMode = AssistantTravelMode.any
    /// 「不要搭公車」, 「只搭捷運」, 「避開紅線」: routes that break them are left out while others exist.
    var constraints = TripConstraints() { didSet { if constraints != oldValue { durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true) } } }
    /// No route kept the constraints, so the usual ones are shown with a note.
    @Published var constraintsUnmet = false
    var forecast = VehicleArrivalForecast()
    struct CachedDuration {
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
    var durationCache: [String: CachedDuration] = [:]
    /// The vehicles coming to each boarding stop at one moment: asked many times while one option's
    /// time is worked out (each ride's wait looks at every ride), and scanning the city's buses each time.
    var departuresCache: [String: [BoardingDeparture]] = [:]
    var verifiedPool: [JourneyOption] = []
    /// Checked routes turned down only because a walk is long; offered when nothing else but a taxi is left.
    var farWalks: [String: JourneyOption] = [:]
#if DEBUG
    var testRejections: [String] = []
    /// Why a planned route is not on offer, for the usability runs.
    var testPool: [String] {
        // Asked for with every frame of the home screen; timing every route each time kept a slow test machine busy.
        let key = "\(Int(Date().timeIntervalSince1970 / 5))|\(verifiedPool.count)|\(testRejections.count)"
        if let known = testPoolMemo, known.key == key { return known.value }
        let value = poolForTests()
        testPoolMemo = (key, value)
        return value
    }
    private var testPoolMemo: (key: String, value: [String])?
    private func poolForTests() -> [String] {
        verifiedPool.map { option in
            option.id + " " + (option.walkIssue ?? unavailableBoarding(option).map { "\($0.route) \($0.status)" } ?? duration(option, at: JourneyDuration.previewDate(Date())).map { String(Int($0.totalSeconds)) } ?? "untimed")
        } + testRejections.map { "rejected " + $0 }
    }
#endif
    var walkingCache: [String: (leg: WalkingLeg, date: Date)] = [:]
    // Briefly share unavailable endpoints across combinations, while allowing a
    // transient failure to recover. A new explicit search always tries them again.
    var unavailableStreets: [String: (leg: WalkingLeg, date: Date)] = [:]
    var walkingRequests: [String: (id: UUID, task: Task<WalkingLeg, Error>)] = [:]
    var primaryStreetKeys = Set<String>()
    var ordinaryStreetKeys = Set<String>()
    var hadTemporaryStreetFailure = false
    var planBegan = 0.0
    /// Milliseconds from the start of the current plan to each stage, for the timing state the usability tests read.
    var timeline: [String: Int] = [:]
    func mark(_ stage: String) {
        if timeline[stage] == nil { timeline[stage] = Int((ProcessInfo.processInfo.systemUptime - planBegan) * 1000) }
    }
    var recordedFirstChoice = false
    @Published var optionLabels: [String: String] = [:]
    @Published var optionReasons: [String: String] = [:]
    @Published var comparisonChanged = false
    /// The rider chose another route before this one was recommended: it is pointed out, never switched to.
    @Published var better: BetterRoute?
    /// Nobody had touched a route yet, so this one has just taken the large card.
    @Published var promoted: BetterRoute?
    var lastPromotion = Date.distantPast
#if DEBUG
    /// Every change of the large card nobody had touched, for a check that looks after it has happened.
    var promotions: [[String: String]] = []
#endif
    /// What was recommended when the rider chose; picking something else then was deliberate.
    var seenRecommendation: String?
    /// How long the chosen route took at that time: once its bus has gone, the recommendation is worth another look.
    var chosenTiming: JourneyDuration?
    /// How long every listed route took when the list was last put in order.
    var listedTimings: [String: JourneyDuration] = [:]
    var alertedRoutes = Set<String>()
    @Published var alternativeTransitSeconds: Double?
    var alternativeTransitUpdatedAt = Date.distantPast
    var alternativeTask: Task<Void, Never>?
    var evaluatingRemainingJourney = false
    @Published var walkingProgress: WalkingProgress?
    @Published var walkingLegIndex: Int?
    @Published var walkingRecalculating = false
    @Published var walkingRouteUnavailable = false
    @Published var walkingRevision = 0
    @Published var walkingRouteRevision = 0
    var walkingTask: Task<Void, Never>?
    var walkingRequest: MKDirections?
    var walkingGeneration = UUID()
    var lastWalkingRequestAt = Date.distantPast

    // MARK: A ride in a taxi or an Uber

    /// Where a ride by car stands. The rider says so, or the phone's own movement does.
    enum CarRide: Equatable { case notCalled, called, aboard }
    @Published var carRide = CarRide.notCalled
    @Published var drivingProgress: DrivingProgress?
    /// The leg the rider got out of at its station, with the train still to board.
    @Published var leftCar: Int?
    /// The leg as it was planned, for a step back.
    var plannedDrive: (index: Int, leg: WalkingLeg)?
    var lastDrivingRequestAt = Date.distantPast
    /// Set by the app: whether a trip from this origin can be set out on now.
    var startsElsewhere: @MainActor () -> Bool = { false }
    /// The trip has just begun with the call for a car: the map takes over from the route list.
    var onCarStarted: (@MainActor (Int) -> Void)?
    var lastDrivingFix: (coordinate: Coordinate, accuracy: Double, timestamp: Date)?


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
    /// The driven roads on the map: a line of their own, not the dots of a walk.
    var carCoordinates: [[Coordinate]] {
        guard let option = selected else { return [] }
        if started {
            guard let index = carLeg else { return [] }
            return [walkingCoordinates(at: index)].filter { $0.count >= 2 }
        }
        return option.walks.filter(\.drives).map(\.coordinates).filter { $0.count >= 2 }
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
            if fresh.first?.id == options.first?.id { challenger = nil }
            var orderedIDs = fresh.map(\.id)
            if selectionConfirmed, let selectedID, !orderedIDs.contains(selectedID) { orderedIDs.append(selectedID) }
            let updatedLabels = labels(for: options, recommendedOption: fresh.first, at: date)
            if orderedIDs != options.map(\.id) || updatedLabels != optionLabels || rushes(among: options) != listedRushes || anySlipped(at: date) { publishRecommendations() }
        }
    }
    /// A bus that leaves changes a trip without any news from the feeds. The card says so within seconds, so
    /// 「推薦」 and the order must not wait for the next answer.
    func passTime() {
        guard !started, !planning, !checkingWalks, !verifiedPool.isEmpty, patienceOver || anySlipped(at: JourneyDuration.previewDate(Date())) else { return }
        publishRecommendations()
    }
    func updateSettings(_ settings: LiveSettings) {
        durationCache.removeAll(keepingCapacity: true); departuresCache.removeAll(keepingCapacity: true); preferences = settings.planning
        if !started, !verifiedPool.isEmpty { publishRecommendations(patiently: false) }
    }
    var bikeNetwork = BikeNetwork.empty
    var bikeAvailability: BikeAvailability?
    var pickupTask: Task<Void, Never>?
    var pickupGeneration = UUID()
    @Published var changingBikeStation = false
    @Published var bikeStationUpdateMessage: String?
    var bikeRefinementTask: Task<Void, Never>?
    var attemptedBikeConnections = Set<String>()
    var connectionBases: [String: JourneyOption] = [:]
    var integratedSearchHasSupply = false
    var lastIntegratedBikeSearch = Date.distantPast
    var lastIntegratedSupplyAt = Date.distantPast
    var stationRefinements: [String: Date] = [:]
    /// Set by the interface fixture where the station a rider is heading to runs out: the
    /// offered stations stay as they are, so the warning and the manual switch can be checked
    /// instead of being replaced by a quietly refined choice or a newly found whole-trip ride
    /// from another station (which reuses the same option id).
    var holdsBikeStations = false
    var searchedBikeGateways = false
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
    static let missedTrainStatus = -9
    func cancelRequests() {
        primaryStreetKeys = []; ordinaryStreetKeys = []
        endWalkingGuidance()
        pickupTask?.cancel(); pickupTask = nil; pickupGeneration = UUID()
        changingBikeStation = false; bikeStationUpdateMessage = nil
        bikeRefinementTask?.cancel(); bikeRefinementTask = nil
        walkingRequests.values.forEach { $0.task.cancel() }; walkingRequests = [:]
        unavailableStreets = [:]
        task?.cancel(); task = nil; alternativeTask?.cancel(); alternativeTask = nil; directions.forEach { $0.cancel() }; directions = []
        generation = UUID(); planning = false; checkingWalks = false; awaitingVerdict = false; verdictGiven = false; challenger = nil; comparedRoutes = []
        better = nil; promoted = nil
    }

#if DEBUG
    var auditStreetDiagnostics = false
    var testCycle: ((WalkingLeg) async throws -> WalkingLeg)?
    var testStreet: ((WalkingLeg, MKDirectionsTransportType) async throws -> WalkingLeg)?
    /// Lets a check count what the street questions are spent on.
    var testGate: DirectionsRequestGate?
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

import SwiftUI
import Combine
import UIKit
import TransitCore

enum BrowseMode: String, CaseIterable, Identifiable {
    case stops = "站牌", routes = "路線"
    var id: Self { self }
}

/// A shop, landmark or other place tapped on the map; it can become a trip destination.
struct MapPlaceSelection: Equatable {
    let name: String
    let englishName: String?
    let kind: String
    let coordinate: Coordinate
    var localizedName: String { AppLanguage.current == .english ? englishName ?? name : name }
    static func == (a: MapPlaceSelection, b: MapPlaceSelection) -> Bool {
        a.name == b.name && a.kind == b.kind && a.coordinate.latitude == b.coordinate.latitude && a.coordinate.longitude == b.coordinate.longitude
    }
}

enum MapFocus {
    case coordinate(Coordinate)
    case station(String)
    case userLocation
    case route(String)
    case vehicle(String)
    case metroTrain(String)
    case journey([Coordinate])
    case cityOverview
    case returnToCity
    case leaveCity
}

enum UserMapMode: String { case free, north, heading }

actor StationLookup {
    private var results: [String: [Station]] = [:]
    private var order: [String] = []
    func search(metadata: TransitMetadata, query: String, near point: Coordinate, favorites: Set<String>, recent: [String],
                limit: Int, settingsRevision: Int, vocabulary: SearchVocabulary) -> [Station] {
        let key = "\(metadata.revision):\(settingsRevision):\(query):\(point.latitude):\(point.longitude):\(favorites.sorted()):\(recent):\(limit)"
        if let value = results[key] { return value }
        let value = metadata.stationSearch.search(query, near: point, favorites: favorites, recent: recent, limit: limit, vocabulary: vocabulary)
        results[key] = value; order.append(key)
        if order.count > 24 { results.removeValue(forKey: order.removeFirst()) }
        return value
    }
}

@MainActor
final class TransitAppModel: ObservableObject {
    let purchases = ProPurchases()
    let commutes = CommuteLibrary()
    let commuteHabits = CommuteHabitStore()
    /// 「提醒我出發」: the one trip that waits for its time.
    let departures = DepartureReminders()
    var recordedCommuteStart = false

    // MARK: Pro features and free daily trials
    /// Free uses of Pro features today (three per Taipei day; the same bus again costs nothing).
    @Published private(set) var allowance: DailyAllowance = {
        guard let bytes = UserDefaults.standard.data(forKey: "proDailyAllowance.v1"),
              let value = try? JSONDecoder().decode(DailyAllowance.self, from: bytes) else { return DailyAllowance() }
        return value
    }()
    // MARK: Alighting reminder (Pro)
    let alightReminder = AlightReminder()
    @Published var alightReminderOn: Bool = UserDefaults.standard.object(forKey: "alightReminderOn") as? Bool ?? true {
        didSet { UserDefaults.standard.set(alightReminderOn, forKey: "alightReminderOn"); synchronizeNavigationState() }
    }
    @Published var navigationReadiness = NavigationReadiness()
    @Published var liveActivityState: NavigationFeatureState = .checking
    @Published var liveActivityRunning = false

    // MARK: Live Activity and Home Screen widget (Pro)
    let rideActivity: RideActivityController
    let commuteWidget = CommuteWidgetBridge()
    /// The saved trip whose plan is on screen; its first ride is what the widget will watch.
    var activeSavedJourneyID: UUID?
    var widgetPlanning = false
    /// Pro setting: show the trip on the Lock Screen and in the Dynamic Island.
    @Published var rideActivityOn: Bool = UserDefaults.standard.object(forKey: "rideActivityOn") as? Bool ?? true {
        didSet { UserDefaults.standard.set(rideActivityOn, forKey: "rideActivityOn"); synchronizeNavigationState() }
    }
#if DEBUG
    /// Interface verification reads whether the system accepted the Live Activity.
    @Published var rideActivityDebug = "none"
#endif
    /// A widget link that arrived before routes were loaded; opened once they are.
    var pendingSavedJourneyID: UUID?
    /// Its notice was tapped before the network was ready.
    var pendingDepartureReminder = false
    var synchronizingNavigation = false
    @Published var resumeJourneyRequested = false

    /// End of a free 15-minute look at live metro trains.
    @Published private(set) var liveTrainsUntil: Date?
    /// A short, dismissible note about Pro (a trial used, or none left today). Never blocks navigation.
    @Published var proNote: String?
    @Published var showingProPlans = false
    static let liveTrainTrialMinutes = 15
    private var unlimitedTrials: Bool {
#if DEBUG
        // Interface verification fixtures exercise every feature without spending trials,
        // except the free-tier check, which verifies the trial path itself.
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--free-tier-check") { return false }
        return arguments.contains { $0.hasPrefix("--preview-") || $0.hasPrefix("--usability") || $0.hasPrefix("--test-") }
#else
        return false
#endif
    }
    var hasProAccess: Bool { purchases.hasPro || unlimitedTrials }
    /// Live metro trains on the map: Pro, or during a free 15-minute look.
    var showsLiveTrains: Bool { hasProAccess || (liveTrainsUntil.map { $0 > Date() } ?? false) }
    var freeTrialsLeft: Int { allowance.remaining(at: Date()) }
    func spendTrial(_ id: String, limitNote: String) -> Bool {
        if hasProAccess { return true }
        let before = allowance.remaining(at: Date())
        let allowed = allowance.use(id, at: Date())
        if let bytes = try? JSONEncoder().encode(allowance) { UserDefaults.standard.set(bytes, forKey: "proDailyAllowance.v1") }
        let after = allowance.remaining(at: Date())
        if !allowed { proNote = limitNote }
        else if after < before { proNote = AppText.text("已使用免費試用，今日剩 %@ 次", after) }
        return allowed
    }
    /// The follow camera on a bus. Pro, or one of today's free trials (the same bus again is free).
    func beginFollowing(_ vehicleID: String) -> Bool {
        spendTrial("bus:" + vehicleID, limitNote: AppText.text("今日免費跟隨已用完，Pro 可無限跟隨"))
    }
    /// A free 15-minute look at the live metro trains.
    func startLiveTrainTrial() {
        guard !showsLiveTrains else { return }
        guard spendTrial("metro-trains:" + String(Int(Date().timeIntervalSince1970)),
                         limitNote: AppText.text("今日免費試用已用完，Pro 可隨時查看即時列車")) else { return }
        liveTrainsUntil = Date().addingTimeInterval(Double(Self.liveTrainTrialMinutes) * 60)
        metroRevision += 1
    }
    /// A free look that ran out hides the trains and stops following them.
    private func expireLiveTrainTrial() {
        guard !hasProAccess, let until = liveTrainsUntil, until <= Date() else { return }
        liveTrainsUntil = nil; followingTrain = false
        if boardedAt == nil { selectedTrainID = nil }
        metroRevision += 1
    }
    @Published var tripPreference: RoutePreference?
    var effectivePlanning = LiveSettings.Planning()
    @Published var journeySuggestion: JourneySuggestion?
    let alternativePlanner = JourneyPlannerModel()
    var alternativeJourneyTask: Task<Void, Never>?
    var alternativeJourneyGeneration = UUID()
    var alternativeCheckedAt = Date.distantPast
    var dismissedJourneySuggestions: [String: Date] = [:]
    /// Why tapping 「改走」 changed nothing; shown for a few seconds in the offer's place.
    @Published var lapsedOffer: String?
    /// Bumped when a stop's place is found, so the map redraws its numbers.
    @Published var assistantStopsRevision = 0
    @Published var assistantTrip: AssistantTrip?
    /// 用一句話規劃 for the whole app: the route panel, Siri and the sheet share one request.
    private(set) lazy var assistant = JourneyAssistantSession(model: self)
    /// The voice conversation (Pro).
    private(set) lazy var voiceChat = VoiceConversation(model: self)
    lazy var navigationVoice = NavigationVoice(model: self)
    /// A sentence from Siri waiting for the route panel to open.
    @Published var pendingAssistantRequest: String?
    @Published var metadata = TransitMetadata()
    @Published var snapshot = TransitSnapshot()
    /// Keep bus health before metro estimates are independently re-anchored for planning.
    @Published var busArrivals = EstimateFeed()
    @Published var metroRealtime: MetroRealtime?
    @Published var metroRevision = 0
    /// Recent official "train entering station" sightings, kept for 15 minutes.
    @Published var metroPlatformEvents: [MetroPlatformEvent] = []
    /// Trains placed from platform sightings until an authorized per-train feed is connected.
    @Published var estimatedTrains: [MetroTrainReport] = []
    var trainTracker = MetroTrainTracker()
    /// The open feed is a few kilobytes and answers "not modified" between rewrites, so it is
    /// polled whenever the app is in the foreground and trains are drawn on the map. It runs on its
    /// own task: a slow metro response must never hold back bus positions.
    var platformTask: Task<Void, Never>?
    var platformGeneration = UUID()
    // MARK: The airport line, live
    /// Taoyuan Metro says each minute where every train of its line is and how full. The trains on the map keep running by
    /// their timetable; this tells how late each one is.
    var airportTracker: AirportLineTracker?
    var airportNews: [String: LiveTrainNews] = [:]
    var airportTask: Task<Void, Never>?
    var airportStations: [Coordinate] = []

    // MARK: Live arrivals outside Taipei, and the railway's delays

    var cityFeeds: [CityLiveQuestion: EstimateFeed] = [:]
    var railNews: [String: LiveTrainNews] = [:]
    @Published var railDelays: [String: RailDelay] = [:]
    var railDelaysAt = Date.distantPast
    var cityLiveTask: Task<Void, Never>?
    // MARK: Trains by timetable
    /// The railways, 高雄 and 台中: nobody reports where their trains are, so they run by the published times.
    @Published var scheduledTrains: [RunningTrain] = []
    var scheduleTask: Task<Void, Never>?
#if DEBUG
    /// Seconds from opening the app to the tracks being known, the first trains, and the railways' trains.
    var scheduleSeconds: [String: Double] = [:]
#endif
    // MARK: YouBike stations
    @Published var bikeNetwork = BikeNetwork.empty
    @Published var bikeAvailability: BikeAvailability?
    /// Docks are drawn at street zoom; the preference and the remote switch can both hide them.
    /// Dark colours and the dark map while navigating between sunset and sunrise.
    @Published var nightNavigation: Bool = UserDefaults.standard.object(forKey: "nightNavigation") as? Bool ?? true {
        didSet {
            guard nightNavigation != oldValue else { return }
            UserDefaults.standard.set(nightNavigation, forKey: "nightNavigation")
        }
    }
    @Published var bikeStationsOn: Bool = UserDefaults.standard.object(forKey: "bikeStationsOn") as? Bool ?? true {
        didSet {
            guard bikeStationsOn != oldValue else { return }
            UserDefaults.standard.set(bikeStationsOn, forKey: "bikeStationsOn")
            if bikeStationsOn { pollBikesInBackground() } else { selectedBikeStationID = nil }
        }
    }
    // MARK: Fares
    /// The rider's ticket type, which every option's fare and transfer discount is worked out for.
    @Published var fareClass: FareClass = UserDefaults.standard.string(forKey: "fareClass").flatMap(FareClass.init(rawValue:)) ?? .adult {
        didSet { UserDefaults.standard.set(fareClass.rawValue, forKey: "fareClass") }
    }
    /// A TPASS 基北北桃 monthly pass: the metro and city bus rides it covers cost nothing more.
    @Published var tpassOn: Bool = UserDefaults.standard.bool(forKey: "tpassOn") {
        didSet { UserDefaults.standard.set(tpassOn, forKey: "tpassOn") }
    }
    @Published var selectedBikeStationID: String?
    @Published var selectedBikeStationReturning = false
    var showsBikeStations: Bool {
        guard bikeStationsOn, liveSettings.display.bikeStations, !bikeNetwork.stations.isEmpty else { return false }
        // On a trip without a bicycle, dozens of dots only hide the way.
        return !(planner.started && planner.selected?.cycles == false) || selectedBikeStationID != nil
    }
    var selectedBikeStation: BikeStation? { selectedBikeStationID.flatMap { bikeNetwork.station($0) } }
    func bikeDock(_ id: String) -> BikeDock? { bikeAvailability?.dock(id) }
    func selectBikeStation(_ id: String, returning: Bool? = nil) {
        guard bikeNetwork.station(id) != nil else { return }
        tappedPlace = nil
        selectedBikeStationReturning = returning ?? planner.selected?.walks.contains(where: { $0.bike?.dropoff.id == id }) ?? false
        selectedBikeStationID = id
        Haptics.selection()
        pollBikesInBackground()
    }
    /// The feed is a single city-wide file, so it runs on its own task at its own pace:
    /// a slow YouBike response must never hold back bus positions.
    private var bikeTask: Task<Void, Never>?
    private var bikeGeneration = UUID()
    /// Counts are also needed while a planned trip rides a YouBike, whether or not the map
    /// is showing stations: the rider has to know if their station has run out.
    private var needsBikeCounts: Bool {
        showsBikeStations || selectedBikeStationID != nil || planner.cyclingInPlan ||
            (liveSettings.planning.bikeRouting && !planner.started)
    }
    /// Interface checks run on explicitly fixed counts; neither the saved counts read at launch
    /// nor a live fetch may replace them once the scenario is installed.
    private var holdsFixtureBikeCounts: Bool {
#if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--usability-fixture") && previewNotice != nil
#else
        return false
#endif
    }
    func pollBikesInBackground() {
        if holdsFixtureBikeCounts { return }
        guard runsLiveWork, needsBikeCounts, bikeTask == nil else { return }
        let token = UUID(); bikeGeneration = token
        let network = bikeNetwork
        bikeTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.bikeGeneration == token { self.bikeTask = nil } }
            let packet = await self.service.bikeAvailability(network: network)
            // A download begun before the controlled UI scenario was installed
            // must not replace its explicit station counts afterwards.
            if self.holdsFixtureBikeCounts { return }
            if !Task.isCancelled, self.runsLiveWork, self.bikeGeneration == token,
               let packet, packet != self.bikeAvailability {
                self.bikeAvailability = packet
                self.planner.updateBikes(network: self.bikeNetwork, availability: packet)
                self.considerJourneyAlternative(force: self.planner.bikeAlert != nil)
            }
        }
    }
    @Published var selectedTrainID: String?
    @Published var followingTrain = false
    @Published private(set) var loading = true
    @Published private(set) var loadError: String?
    @Published private(set) var metadataNotice: String?
    @Published var isActive = false
    @Published private(set) var refreshing = false
    @Published var mode: BrowseMode = .stops
    @Published var query = ""
    @Published var selectedStationID: String?
    @Published var selectedRouteID: String?
    @Published var routeBoardingStopID: String?
    var routeOverviewReturn: (route: String, direction: String, variants: Bool, stop: String?)?
    var routeOriginStationID: String?
    var canReturnToRouteOverview: Bool { selectedVehicleID != nil && routeOverviewReturn != nil }
    var canReturnToRouteStation: Bool { selectedVehicleID == nil && selectedRouteID != nil && routeOriginStationID != nil }
    func returnToRouteStation() {
        guard let id = routeOriginStationID, let station = metadata.stations[id] else { return }
        selectStation(station)
    }
    func returnToRouteOverview() {
        guard let saved = routeOverviewReturn, let route = metadata.route(saved.route) else { return }
        selectRoute(route, direction: saved.direction, variantOnly: !saved.variants, boardingStopID: saved.stop)
        routeOverviewReturn = nil
    }
    @Published var allRouteVariants = true
    @Published var selectedVehicleID: String?
    struct BoardedVehicle {
        let rideID: String
        let vehicleID: String
        let plate: String
    }
    @Published var boardedVehicle: BoardedVehicle?
    var boardedAt: Date?
    @Published var direction = "0"
    @Published var following = false
    @Published var cityFleetMode = false
    @Published var highlightVehicle = true
    let sheetHeight = SheetHeight()
    var sheetDetent: PresentationDetent {
        get { sheetHeight.detent }
        set { if sheetHeight.detent != newValue { sheetHeight.detent = newValue } }
    }
    /// The arriving-bus list is presented from the root view, so rebuilding the
    /// waiting card while it settles cannot drop the request.
    @Published var showingArrivingVehicles = false
    @Published var showingRideStops = false
    /// Set by the saved-trip list inside Settings: close Settings and show the trip's routes.
    @Published var showSavedJourneyRequested = false
    @Published var focus: MapFocus?
    @Published var tappedPlace: MapPlaceSelection?
    @Published var focusRevision = 0
    @Published var selectionRevision = 0
    /// Bumped by a tap on empty map while a station is selected; the map screen lets go of the station
    /// and closes its sheet.
    @Published var mapDismissRevision = 0
    @Published var mapError: String?
    /// The streets have not arrived after several seconds: said on the map, which is otherwise just empty.
    @Published var mapSlow = false
    @Published private var networkPreview: TransitMetadata?
    /// The metros and railways to draw, already there before the bus catalogs are read.
    var railways: TransitMetadata { metadata.metro.stations.isEmpty ? networkPreview ?? metadata : metadata }
    @Published var mapWasMoved = false
    @Published var userMapMode: UserMapMode = .free
    @Published var stationBrowsing = false
    @Published var stationBrowseCenter: Coordinate?
    @Published var stationMapResults: [Station] = []
    var browseQuery = ""
    var mapCenter: Coordinate?
    /// Whether the map is over a city whose buses the app follows; elsewhere their feed is nobody's concern.
    @Published var mapShowsBuses = true
    @Published var favorites: Set<String>
    @Published var recentStationIDs: [String]
    @Published var recentRouteIDs: [String]
    @Published private(set) var liveSettings = LiveSettings.defaults
    @Published private(set) var language = AppLanguage.current
    var presentationSettings: LiveSettings {
        var settings = liveSettings; settings.language = language; return settings
    }
    func setLanguage(_ value: AppLanguage) {
        guard value != language else { return }
#if DEBUG
        debugActions.append("language:" + value.rawValue)
#endif
        defaults.set(value.rawValue, forKey: AppLanguage.preferenceKey)
        language = value
        location.updateSettings(presentationSettings)
    }
    private(set) var vocabulary = SearchVocabulary()

    let location = LocationService()
    let planner = JourneyPlannerModel()
    let stationWalk = StationWalkingNavigation()
    private struct WalkReturnSelection {
        let station: String?, route: String?, vehicle: String?, boarding: String?
        let direction: String, variants: Bool, following: Bool, focus: MapFocus?
        let originStation: String?, walkingIndex: Int?, detent: PresentationDetent
    }
    private var walkReturnSelection: WalkReturnSelection?
    func startStationWalk(_ station: Station) {
        guard !stationWalk.isActive else { return }
        walkReturnSelection = WalkReturnSelection(station: selectedStationID, route: selectedRouteID,
            vehicle: selectedVehicleID, boarding: routeBoardingStopID, direction: direction,
            variants: allRouteVariants, following: following, focus: focus,
            originStation: routeOriginStationID, walkingIndex: walkingMapIndex, detent: sheetDetent)
        following = false; followingTrain = false; stopUserTracking()
        location.setWalkingNavigation(true); location.request()
        var target = station
        if station.mode != .bus, let exit = metadata.nearestExit(stationID:station.id,to:location.displayCoordinate ?? station.coordinate) {
            target = Station(id:station.id,name:station.name + " · " + exit.name,coordinate:exit.coordinate,
                address:station.address,bearing:station.bearing,stopIDs:station.stopIDs,englishName:station.englishName + " · " + exit.englishName,mode:station.mode)
        }
        stationWalk.begin(target, location: location)
        Haptics.stage()
    }
    func showStationWalkOverview() {
        guard !stationWalk.coordinates.isEmpty else { return }
        focusMap(.journey(stationWalk.coordinates))
    }
    func finishStationWalk() {
        stationWalk.cancel()
        if let saved = walkReturnSelection {
            selectedStationID = saved.station; selectedRouteID = saved.route; selectedVehicleID = saved.vehicle
            routeBoardingStopID = saved.boarding; direction = saved.direction; allRouteVariants = saved.variants
            following = saved.following
            routeOriginStationID = saved.originStation; walkingMapIndex = saved.walkingIndex; sheetDetent = saved.detent
            if let focus = saved.focus { focusMap(focus) }
        }
        walkReturnSelection = nil; updateWalkingLocation()
    }
    let service: TransitService
    private var updateTask: Task<Void, Never>?
    private var updateGeneration = UUID()
    private var metadataTask: Task<Void, Never>?
    private var metadataGeneration = UUID()
    private var settingsTask: Task<Void, Never>?
    private let liveService: LiveSettingsService
    let stationLookup = StationLookup()
    let defaults = UserDefaults.standard
    var arrivalForecast = VehicleArrivalForecast()
#if DEBUG
    var debugActions: [String] = []
    func recordMapTap(_ value: String) { debugActions.append(value) }
    var previewSelectionApplied = false
    var cityFixtureTask: Task<Void, Never>?
    @Published var previewNotice: String?
#endif

    init(service: TransitService = TransitService(), rideActivity controller: RideActivityController? = nil) {
        self.service = service
        self.rideActivity = controller ?? RideActivityController()
        let saved = UserDefaults.standard.string(forKey: AppLanguage.preferenceKey).flatMap(AppLanguage.init(rawValue:))
        var chosen = saved ?? AppLanguage.deviceDefault(Locale.preferredLanguages)
#if DEBUG
        let languageArguments = ProcessInfo.processInfo.arguments
        if let index = languageArguments.firstIndex(of: "--test-language"), languageArguments.indices.contains(index + 1),
           let forced = AppLanguage(rawValue: languageArguments[index + 1]) { chosen = forced }
#endif
        UserDefaults.standard.set(chosen.rawValue, forKey: AppLanguage.preferenceKey)
        language = chosen
        favorites = Set(UserDefaults.standard.stringArray(forKey: "favoriteStations") ?? [])
        recentStationIDs = UserDefaults.standard.stringArray(forKey: "recentStations") ?? []
        recentRouteIDs = UserDefaults.standard.stringArray(forKey: "recentRoutes") ?? []
        var source = LiveSettingsService.productionURL
#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--preview-config-url"), arguments.indices.contains(index + 1),
           let url = URL(string: arguments[index + 1]),
           url.absoluteString.hasPrefix("https://raw.githubusercontent.com/rio10255254/TaipeiBus/") { source = url }
#endif
        liveService = LiveSettingsService(url: source,
            mirror: source == LiveSettingsService.productionURL ? LiveSettingsService.productionMirrorURL : nil,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.4.2",
            cacheDirectory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("LiveSettings"))
        location.onNavigationUpdate = { [weak self] in
            self?.synchronizeNavigationState(publishLocation: true)
        }
        planner.addingCities = { [weak self] metadata, from, to in
            await self?.withCities(metadata, around: [from, to], sources: RegionCatalog.shared.timetables(from: from, to: to)) ?? metadata
        }
        commuteHabits.savedJourneys = { [weak self] in self?.commutes.journeys ?? [] }
        planner.onNavigationChange = { [weak self] in
            guard let self else { return }
            if self.planner.started { self.departures.departed(to: self.planner.destination) }
            self.synchronizeNavigationState()
        }
        alightReminder.onOpenDeparture = { [weak self] in self?.openDepartureReminder() }
        planner.onCarStarted = { [weak self] in self?.showWalkOnMap($0) }
        planner.startsElsewhere = { [weak self] in self?.tripStartsElsewhere ?? false }
        purchases.onAccessChange = { [weak self] in self?.synchronizeNavigationState() }
        alightReminder.onPermissionChange = { [weak self] in self?.synchronizeNavigationState() }
        alightReminder.onOpenJourney = { [weak self] in self?.resumeCurrentJourney() }
        alightReminder.onOpenCommute = { [weak self] id in
            // As from the widget: the routes page opens at once and waits there for the first route.
            guard let self, !self.planner.started, self.commutes.journeys.contains(where: { $0.id == id }) else { return }
            self.pendingSavedJourneyID = id; self.openPendingSavedJourney()
        }
        location.onAuthorizationChange = { [weak self] in self?.objectWillChange.send(); self?.synchronizeNavigationState() }
        rideActivity.canPresentNotice = { [weak self] notice, state in
            guard notice.kind == .alighting else { return true }
            guard let self, let id = state.rideIdentifier, self.alightReminderActive else { return false }
            return self.alightReminder.canPresentInActivity(rideID: id, now: Date())
        }
        rideActivity.didPresentNotice = { [weak self] notice, state in
            guard notice.kind == .alighting, let id = state.rideIdentifier,
                  let self, self.alightReminderActive else { return }
            self.alightReminder.presentedInActivity(rideID: id)
        }
        rideActivity.onDiagnostic = { JourneyDiagnostics.shared.record($0) }
        location.onDiagnostic = { JourneyDiagnostics.shared.record($0) }
        rideActivity.onAvailabilityChange = { [weak self] in
            self?.objectWillChange.send(); self?.synchronizeNavigationState()
        }
    }
    var selectedStation: Station? { selectedStationID.flatMap { metadata.stations[$0] } }
    var selectedRoute: BusRoute? { selectedRouteID.flatMap { metadata.route($0) } }
    var selectedVehicle: BusVehicle? { snapshot.vehicles.first { $0.id == selectedVehicleID } }
    /// Each refresh downloads the whole city's positions; the short tracking cadence is only
    /// worth that traffic while a particular vehicle, train or trip is being watched.
    var refreshSeconds: Double {
        let watching = following || followingTrain || selectedVehicleID != nil || (planner.started && !planner.arrived)
        let refresh = liveSettings.refresh
        return watching ? min(refresh.vehicleSeconds, refresh.trackingSeconds) : refresh.vehicleSeconds
    }
    var selectedRouteName: String? { selectedRoute.map { allRouteVariants ? $0.localizedName : $0.localizedDisplayName } }
    var routeVariants: [BusRoute] { selectedRouteID.map { metadata.variants(routeID: $0) } ?? [] }
    var routeDirections: [String] {
        selectedRouteID.map { metadata.directions(routeID: $0, allVariants: allRouteVariants) } ?? ["0", "1"]
    }
    var routeStops: [BusStop] {
        selectedRouteID.map { metadata.displayStops(routeID: $0, direction: direction, allVariants: allRouteVariants) } ?? []
    }
    var routePaths: [[Coordinate]] {
        selectedRouteID.map { metadata.displayPaths(routeID: $0, direction: direction, allVariants: allRouteVariants) } ?? []
    }
    var routeBoardingStop: BusStop? {
        guard let id = routeBoardingStopID, let stop = metadata.stops[id],
              stop.direction == direction, let route = selectedRoute, metadata.route(at: stop)?.parentID == route.parentID else { return nil }
        return stop
    }
    var mapLabelStation: Station? {
        if stationWalk.isActive || selectedVehicleID != nil { return nil }
        return selectedStation ?? routeBoardingStop.flatMap { metadata.stations[$0.stationID] }
    }
    var routeMapVehicles: [BusVehicle] {
        guard let id = selectedRouteID else { return [] }
        var seen = Set<String>()
        return routeDirections.flatMap { metadata.vehicles(routeID: id, direction: $0, allVariants: allRouteVariants, in: snapshot.vehicles) }
            .filter { seen.insert($0.id).inserted }
    }
    func chooseRouteBoardingStop(_ stop: BusStop) {
        routeBoardingStopID = stop.id
        focusMap(.station(stop.stationID))
        Haptics.selection()
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { if !active { synchronizeNavigationState() }; return }
        isActive = active
        if !planner.started || planner.arrived { rideActivity.endAll() }
        commuteHabits.scheduleReminders()
        JourneyDiagnostics.shared.record(active ? "scene_active" : "scene_inactive")
        if active { Task { [weak self] in
            await self?.refreshNavigationPermissions()
            await self?.purchases.refreshAccess(); self?.applyPersonalPreferences()
        } }
        synchronizeNavigationState()
        location.setActive(active)
        recordIslandDiagnostics(active ? "foreground" : "leave")
        if !active {
            clearJourneySuggestion(); alternativeCheckedAt = .distantPast
            updateLiveSurfaces()
            settingsTask?.cancel(); settingsTask = nil
            // A trip in progress keeps its refresh loop; it stops itself when the trip ends.
            if journeyInBackground { return }
            updateTask?.cancel(); updateTask = nil; settingsTask?.cancel(); settingsTask = nil
            metadataTask?.cancel(); metadataTask = nil; metadataGeneration = UUID()
            platformTask?.cancel(); platformTask = nil; platformGeneration = UUID()
            cityLiveTask?.cancel(); cityLiveTask = nil; bikeTask?.cancel(); bikeTask = nil; bikeGeneration = UUID()
            scheduleTask?.cancel(); scheduleTask = nil
            return
        }
        runSchedule()
        settingsTask = Task { [weak self] in
            guard let self else { return }
            if let cached = await liveService.cached() { await applyLiveSettings(cached) }
            while !Task.isCancelled {
                if let packet = await liveService.refresh(current: liveSettings), !Task.isCancelled { await applyLiveSettings(packet) }
                var interval = liveSettings.refresh.settingsSeconds
#if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--preview-live-update") { interval = 5 }
#endif
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            }
        }
        // Returning from the Lock Screen during a trip: the loop never stopped.
        guard updateTask == nil else { return }
        let updateToken = UUID(); updateGeneration = updateToken
        updateTask = Task { [weak self] in
            guard let self else { return }
            defer { if updateGeneration == updateToken { updateTask = nil } }
            do {
                if bikeNetwork.stations.isEmpty {
                    bikeNetwork = await service.bikeNetwork()
                    planner.updateBikes(network: bikeNetwork, availability: bikeAvailability)
                }
                if let cached = await service.cachedBikeAvailability(network: bikeNetwork), !holdsFixtureBikeCounts {
                    bikeAvailability = cached
                    planner.updateBikes(network: bikeNetwork, availability: cached)
                }
                pollBikesInBackground()
                // The fare table is decoded on first use; off the main thread now, not while the first routes appear.
                Task.detached(priority: .utility) { _ = FareTable.shared }
                // The tracks are drawn at once; the two cities' bus catalogs take longer to read.
                if metadata.routes.isEmpty { networkPreview = await service.railways() }
                if let cached = await service.cachedMetadata() { metadata = await service.withCities(cached); loading = false; loadError = nil }
                else if let offline = await service.offlineMetroMetadata() { metadata = await service.withCities(offline); loading = false; loadError = nil }
#if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--preview-metro-fixture") { applyPreviewSelection() }
#endif
                // A working bundled/cached network can plan immediately. Downloads of
                // shapes, station catalogs and travel profiles must not hold live GPS/ETA.
                if metadata.routes.isEmpty { metadata = try await service.withCities(service.prepare()) }
                addCitiesInBackground()
                // Start the first GPS/ETA poll before optional catalog work can
                // occupy the service actor. The bundled network is already usable.
                openPendingSavedJourney()
                metadataNotice = await service.metadataNotice
                loading = false; loadError = nil
#if DEBUG
                // AI interface checks use the real bundled route catalog and the
                // existing explicitly labelled fixtures, without waiting for a live poll.
                if ProcessInfo.processInfo.arguments.contains("--test-ai-ui") {
                    previewNotice = "介面驗證用資料 · 非即時車輛"
                    applyPreviewSelection()
                    return
                }
#endif
                while !Task.isCancelled {
                    location.requestIfAuthorized()
                    let requestStartedAt = ProcessInfo.processInfo.systemUptime
                    async let rail = service.metroRealtime(network: metadata.metro)
                    pollPlatformInBackground()
                    pollAirportLineInBackground()
                    pollCityLiveInBackground()
                    pollBikesInBackground()
                    let result = await service.refresh(onPartial: { [weak self] value in await self?.receivePartialSnapshot(value) })
                    guard !Task.isCancelled else { return }
                    if let packet = await rail, packet != metroRealtime { metroRealtime = packet; metroRevision += 1 }
                    applySnapshot(result)
                    prepareMetadataInBackground()
                    updateEstimatedTrains(with: nil)
                    expireLiveTrainTrial()
                    updateAlightReminder()
                    navigationVoice.update()
                    updateLiveSurfaces()
                    if !isActive, !journeyInBackground {
                        // The trip ended behind the Lock Screen: stop like a normal suspension.
                        location.setBackgroundNavigation(false)
                        platformTask?.cancel(); platformTask = nil; platformGeneration = UUID()
                        cityLiveTask?.cancel(); cityLiveTask = nil; bikeTask?.cancel(); bikeTask = nil; bikeGeneration = UUID()
                        metadataTask?.cancel(); metadataTask = nil; metadataGeneration = UUID()
                        updateTask = nil; return
                    }
#if DEBUG
                    applyPreviewSelection()
#endif
                    // Wake within a second when the user starts following something mid-wait.
                    while true {
                        // Behind the Lock Screen a slower pace still moves the countdown and stops on time.
                        let interval = isActive ? refreshSeconds : max(refreshSeconds, 15)
                        let remaining = interval - (ProcessInfo.processInfo.systemUptime - requestStartedAt)
                        if remaining <= 0.25 { try await Task.sleep(for: .seconds(0.25)); break }
                        try await Task.sleep(for: .seconds(min(remaining, 1)))
                    }
                }
            } catch {
                if !Task.isCancelled { loading = false; loadError = "無法取得路線與站牌，請檢查網路後重試" }
            }
        }
    }

    private func prepareMetadataInBackground() {
        guard runsLiveWork, metadataTask == nil else { return }
        let token = UUID(); metadataGeneration = token
        metadataTask = Task { [weak self] in
            guard let self else { return }
            defer { if metadataGeneration == token { metadataTask = nil } }
            do {
                let prepared = try await service.withCities(service.prepare())
                guard !Task.isCancelled, runsLiveWork, metadataGeneration == token else { return }
#if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--usability-fixture"), previewNotice != nil { return }
#endif
                if prepared.revision != metadata.revision { metadata = prepared }
                metadataNotice = await service.metadataNotice
                openPendingSavedJourney()
            } catch {
                // Keep the usable network and independent live polling. A failed
                // catalog refresh cannot permanently stop the city's GPS/ETA loop.
                if !Task.isCancelled, metadataGeneration == token {
                    metadataNotice = AppText.text("路線與站牌使用內建官方資料，等待更新")
                }
            }
        }
    }

    func retry() { setActive(false); setActive(true) }
    var visibleBusDataNeeds: (positions: Bool, arrivals: Bool) {
        if stationWalk.isActive || selectedBikeStationID != nil || selectedTrainID != nil { return (false, false) }
        if let option = planner.selected {
            if planner.started {
                if case .walk(let index) = planner.currentStep, option.walks.indices.contains(index),
                   option.walks[index].bike != nil { return (false, false) }
                guard planner.activeRide?.route.mode == .bus else { return (false, false) }
            } else if !option.rides.contains(where: { $0.route.mode == .bus }) { return (false, false) }
            return (true, true)
        }
        if planner.destination != nil { return (false, false) }
        if selectedStation.map({ $0.mode != .bus }) == true || selectedRoute.map({ $0.mode != .bus }) == true {
            return (false, false)
        }
        let chosen = selectedStation != nil || selectedRoute != nil
        return (chosen || mapShowsBuses, chosen)
    }
    private func applyLiveSettings(_ packet: LiveSettingsPacket) async {
        guard packet.settings.revision >= liveSettings.revision else { return }
        vocabulary = packet.vocabulary
        liveSettings = packet.settings
        location.updateSettings(packet.settings)
        applyPersonalPreferences()
        await service.updateSettings(packet.settings)
#if DEBUG
        markLiveSettingsPreview()
#endif
    }
    func refresh() async {
        if isActive, updateTask == nil { retry(); return }
        guard !loading, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        async let packet = liveService.refresh(current: liveSettings)
        let result = await service.refresh(onPartial: { [weak self] value in await self?.receivePartialSnapshot(value) })
        if !Task.isCancelled, isActive { applySnapshot(result) }
        if let update = await packet, !Task.isCancelled, isActive { await applyLiveSettings(update) }
    }

    private func receivePartialSnapshot(_ result: TransitSnapshot) {
        guard runsLiveWork else { return }
        applySnapshot(result)
    }

    func applySnapshot(_ result: TransitSnapshot) {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--usability-fixture"), previewNotice != nil { return }
#endif
        guard result.revision > snapshot.revision else { return }
        busArrivals = withCities(result.estimates)
        snapshot = result; snapshot.estimates = busArrivals
        if let metroRealtime { snapshot.estimates = metroRealtime.applying(to: busArrivals, network: metadata.metro, at: Date()) }
        arrivalForecast.ingest(result.vehicles, metadata: metadata, at: Date(), estimates: busArrivals)
        anchorBoardedVehicle(publish: false)
        planner.updateSnapshot(snapshot, forecast: arrivalForecast)
        considerJourneyAlternative()
#if DEBUG
        markLiveSettingsPreview()
#endif
        guard let id = selectedVehicleID else { return }
        guard let bus = snapshot.vehicles.first(where: { $0.id == id }) else {
            // Keep the passenger's follow choice through a complete signal gap.
            // No position is drawn until a real feed or phone fix returns.
            if hasConfirmedOnboardFollow { return }
            following = false; return
        }
        // Follow a physical bus through a return trip or branch change, keeping its current route visible.
        if selectedRouteID != bus.routeID { selectedRouteID = bus.routeID }
        allRouteVariants = false
        if direction != bus.direction { direction = bus.direction }
    }

    @Published var walkingMapIndex: Int?
    var activeWalkingIndex: Int? {
        if stationWalk.isActive { return nil }
        guard planner.started else { return nil }
        if let walkingMapIndex { return walkingMapIndex }
        if planner.started, case .walk(let index) = planner.currentStep {
            if planner.selected?.walks.indices.contains(index) == true, planner.selected?.walks[index].internalTransfer == true { return nil }
            if planner.leftCar == index { return nil }
            return index
        }
        return nil
    }
    /// The shown trip starts too far from the rider to be set out on now: it was looked up for later or for
    /// someone else. It can be previewed, or planned again from here. Without a recent position, or outside
    /// the service area where nothing can be planned from here, Go stays.
    var tripStartsElsewhere: Bool {
#if DEBUG
        // Fixed interface scenarios stand in for a rider who is already at their start.
        if previewNotice != nil { return false }
#endif
        guard !planner.started, !planner.usingLocation, planner.scheduledDeparture == nil,
              let start = planner.origin?.coordinate, let here = location.coordinate, here.isInTaiwan,
              let updated = location.updatedAt, Date().timeIntervalSince(updated) < 15 * 60 else { return false }
        return here.distance(to: start) - (location.accuracy ?? 0) > 1_500
    }
    func updateWalkingLocation() {
        if stationWalk.isActive {
            location.setWalkingNavigation(true)
            stationWalk.update(location: location)
            return
        }
#if DEBUG
        // Synthetic boarding journeys have their own origin. The test device's fixed city
        // location must not reroute them into a real walk across town; walking QA uses its own fix.
        if ProcessInfo.processInfo.arguments.contains("--usability-fixture"), previewNotice != nil {
            location.setWalkingNavigation(false)
            return
        }
#endif
        // Map inspection may show a later leg while the passenger is walking
        // or on board. Only the actual current step consumes device progress.
        let index: Int?
        if planner.started, case .walk(let current) = planner.currentStep,
           planner.selected?.walks.indices.contains(current) == true,
           planner.selected?.walks[current].internalTransfer != true {
            index = current
        } else { index = nil }
        let inCar = planner.carLeg != nil
        location.setWalkingNavigation(index != nil && !inCar)
        if inCar { location.setRidingNavigation(true) }
        guard let index else {
            if planner.walkingLegIndex != nil { planner.endWalkingGuidance() }
            return
        }
        guard let position = location.usableCoordinate, let accuracy = location.accuracy,
              let timestamp = location.updatedAt else { return }
        planner.updateWalking(index: index, coordinate: position, accuracy: accuracy, timestamp: timestamp, now: Date())
    }
    func clearWalkingMap() {
        walkingMapIndex = nil
        if planner.started, case .walk = planner.currentStep { updateWalkingLocation() }
        else { planner.endWalkingGuidance(); location.setWalkingNavigation(false) }
    }
    var cityTask: Task<Void, Never>?

    /// The main banner and Live Activity describe the departure the rider can
    /// actually reach, rather than a bus leaving before the access walk finishes.
    func boardingInformation(_ ride: TransitRide, at date: Date) -> (label: String, source: String, seconds: Double?) {
        guard ride.route.mode == .bus else { return trainInformation(ride, at: date) }
        let official = snapshot.estimates.value(routeID: ride.route.parentID, stopID: ride.boarding.id, at: date)
        if let official, [-2,-3,-4].contains(official) { return (EstimateFeed.label(official), AppText.text("官方到站"), nil) }
        var ready = 0.0
        if let option = planner.selected, let index = option.rides.firstIndex(where: { $0.id == ride.id }), option.walks.indices.contains(index) {
            let leg = option.walks[index]
            ready = planner.remainingDrive(at: index).map { $0 + leg.stationAllowance } ?? leg.duration ?? 0
            if planner.walkingLegIndex == index, let progress = planner.walkingProgress,
               progress.hasConfirmedProgress {
                let allowance = max(0, (leg.duration ?? 0) - (leg.streetDuration ?? leg.duration ?? 0))
                ready = (leg.bike.map { $0.remaining(meters: progress.remainingDistance).total } ?? progress.remainingSeconds) + allowance
            }
        }
        let wait = BoardingTime.wait(official: official, readyAt: ready,
            buffer: ConnectionTiming.buffer(first: true, walking: ready),
            service: ride.route.servicePlans[ride.direction]?.service(at: date),
            secondsOfDay: BusServiceWindow.secondsOfDay(at: date), boardingOffset: ride.boardingOffsetSeconds,
            minimumServiceWait: ride.route.minimumServiceWait(direction: ride.direction, at: date, fullRouteSeconds: ride.fullRouteSeconds),
            departures: arrivalForecast.departures(for: ride, metadata: metadata, snapshot: snapshot, at: date))
        guard wait.evidence != .unknown else { return (AppText.text("查看班次"), AppText.text("班次資訊"), nil) }
        let seconds = wait.departureSeconds ?? (ready + wait.seconds)
        let label = wait.arrivalLabel(readyAt:ready, at: date)
        let source: String
        switch wait.evidence {
        case .official: source = AppText.text("官方下一班")
        case .gps: source = AppText.text("GPS 估算")
        case .timetable: source = AppText.text("依時刻表")
        case .headway: source = AppText.text("班距估算")
        case .unknown: source = AppText.text("班次資訊")
        }
        return (label, wait.missedNext ? AppText.text("可搭班次 · %@", source) : source, seconds)
    }

    /// The last movement-based arrival while on board. A momentarily stale feed report must not
    /// swap the remaining time for the much more conservative planned ride time and back again.
    var onboardArrival: (rideID: String, arrival: Date, at: Date)?
    @Published var onboardProgress: OnboardProgress?
    var boardedReport: BusVehicle?
    var passedOnboardStops: (rideID: String, ids: Set<String>)?

    /// The Public Transportation Office's notices, newest first, read at most every half hour while routes
    /// or the conversation need them.
    @Published var recentNotices: [OfficialNotice] = []
    var noticesReadAt: Date?

    /// Several views ask for the same trip's duration in the same second, and a sheet's layout can
    /// ask many times in one pass: presenting the itinerary on iOS 17 asked until the main thread was
    /// never free. The answer only changes with its inputs, so it is worked out once per second.
    var durationMemo: [String: JourneyDuration?] = [:]
    /// How long each ride still to come takes, as that duration counted it.
    var rideTimesAhead: [String: RidingTimeEstimate] = [:]

    /// The stations near the rider and near the middle of the map, which move apart.
    var riderSurroundings = StationSurroundings(), mapSurroundings = StationSurroundings()

    /// 「也可搭」 of a ride, kept while the timetables stay the same: the views ask every few seconds.
    /// What the trip under way takes, as last looked at: when a bus it counts on is lost, another way is looked for at once.
    var watchedTrip: (id: String, timing: JourneyDuration)?

    /// The feed reports each bus only every 20–60 s, so on board the rider's phone is ahead of
    /// the reported bus. While the plate is confirmed, a precise fix on that bus's route replaces
    /// the delayed report. Nothing is extrapolated; every position is a real reading.
    @Published var anchorRevision = 0
    var riderAnchored: BusVehicle?
}

import Foundation

public enum TransportMode: String, Codable, Sendable {
    case bus, metro, lightRail, gondola, ferry, train, highSpeed
    /// 捷運, 輕軌, 貓空纜車 and 旗津渡輪: a frequent service one simply walks onto.
    public var isMetro: Bool { self == .metro || self == .lightRail || self == .gondola || self == .ferry }
    /// 台鐵 and 高鐵: one particular train of the timetable.
    public var isTrain: Bool { self == .train || self == .highSpeed }
    /// The SF Symbol of the vehicle.
    public var symbol: String { self == .bus ? "bus.fill" : isTrain ? "train.side.front.car" : self == .gondola ? "cablecar.fill" : self == .ferry ? "ferry.fill" : "tram.fill" }
}

public struct BusRoute: Identifiable, Sendable {
    public let id: String
    public let parentID: String
    public let name: String
    public let variantName: String
    public let departure: String
    public let destination: String
    public var englishName: String = ""
    public var englishVariantName: String = ""
    public var englishDeparture: String = ""
    public var englishDestination: String = ""
    public var aliasName: String = ""
    public var serviceWindows: [String: [BusServiceWindow]] = [:]
    public var servicePlans: [String: BusServicePlan] = [:]
    public var mode: TransportMode = .bus
    public var lineCode: String = ""
    public var lineColor: String = ""
    /// The bus source the route came from (`tpe`, `ntpc`); empty for metro and fixtures.
    public var source: String = ""
    /// Part of another variant of the same route under a number of its own; trips are planned on the whole one.
    public var isPartial = false
    public var displayName: String { variantName.isEmpty ? name : variantName }
    public var localizedName: String { AppLanguage.current == .english && !englishName.isEmpty ? englishName : name }
    public var localizedDisplayName: String {
        AppLanguage.current == .english ? (englishVariantName.isEmpty ? localizedName : englishVariantName) : displayName
    }
    /// A circle line names the way round (「順行」) where others name a terminal.
    public var isLoop: Bool { destination == "順行" && departure == "逆行" }
    /// 「往 淡水」, or 「逆行」 on a circle line.
    public func towardLabel(direction: String) -> String {
        isLoop ? localizedDestination(direction: direction) : AppText.text("往 %@", localizedDestination(direction: direction))
    }
    public func localizedDestination(direction: String) -> String {
        let english = direction == "0" ? englishDestination : direction == "1" ? englishDeparture : ""
        return AppLanguage.current == .english && !english.isEmpty ? english : AppText.text(destination(direction: direction))
    }
    public func destination(direction: String) -> String {
        direction == "0" ? destination : direction == "1" ? departure : "方向未提供"
    }
}

public struct BusStop: Identifiable, Sendable {
    public let id: String
    public let routeID: String
    public let stationID: String
    public let name: String
    public let direction: String
    public var sequence: Int
    public let coordinate: Coordinate
    public var englishName: String = ""
    public var mode: TransportMode = .bus
    public var serviceID: String = ""
    /// A point of the route no bus stops at, such as 「國道1號41Km(虛擬站不停靠)」: it draws and times the line only.
    public var isMarker = false
    /// Coaches pick up in one town and only set down in the next: whether riders may get on and off here.
    public var boards = true
    public var alights = true
    /// The timetable's own ride from the first stop to this one, where the operator publishes it stop by stop.
    public var scheduledSeconds: Double?
    public var localizedName: String { AppLanguage.current == .english && !englishName.isEmpty ? englishName : name }
    public var bilingualName: String { localizedName == name ? name : localizedName + "\n" + name }
}

public struct Station: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let coordinate: Coordinate
    public let address: String
    public let bearing: String
    public var stopIDs: [String]
    public var searchNames: [String] = []
    public var englishName: String = ""
    public var mode: TransportMode = .bus
    public init(id: String, name: String, coordinate: Coordinate, address: String, bearing: String,
                stopIDs: [String], searchNames: [String] = [], englishName: String = "", mode: TransportMode = .bus) {
        self.id = id; self.name = name; self.coordinate = coordinate; self.address = address; self.bearing = bearing
        self.stopIDs = stopIDs; self.searchNames = searchNames; self.englishName = englishName; self.mode = mode
    }
    public var localizedName: String { AppLanguage.current == .english && !englishName.isEmpty ? englishName : name }
    public var bilingualName: String { localizedName == name ? name : localizedName + "\n" + name }
    public var localizedBearing: String { AppText.text(bearingLabel) }
    /// Direction and address on one line. A metro station's address already starts with its code,
    /// which is also its "bearing", so the code is said once.
    public var localizedPlace: String {
        if address.isEmpty { return localizedBearing }
        if bearing.isEmpty || address == bearing || address.hasPrefix(bearing + " ") { return address }
        return localizedBearing + " · " + address
    }
    public var bearingLabel: String {
        ["N": "北向", "NE": "東北向", "E": "東向", "SE": "東南向",
         "S": "南向", "SW": "西南向", "W": "西向", "NW": "西北向"][bearing] ?? bearing
    }
}

public struct BusVehicle: Identifiable, Sendable {
    public let id: String
    public let plate: String
    public let routeID: String
    public let parentRouteID: String
    public let routeName: String
    public let direction: String
    public let destination: String
    public var coordinate: Coordinate
    public let rawCoordinate: Coordinate
    public var heading: Double
    public let speed: Double
    public var observedAt: Date
    public let status: String
    public let lowFloor: Bool
    public let provider: String?
    public var englishRouteName: String = ""
    public var englishDestination: String = ""
    public var localizedRouteName: String { AppLanguage.current == .english && !englishRouteName.isEmpty ? englishRouteName : routeName }
    public var localizedDestination: String { AppLanguage.current == .english && !englishDestination.isEmpty ? englishDestination : AppText.text(destination) }
    public var englishProvider: String? = nil
    public var localizedProvider: String? { AppLanguage.current == .english ? englishProvider ?? provider : provider }
    public var aligned: Bool = false
    public var path: [Coordinate] = []
    public var roadMatch: LineMatch?
    public var travelDirection: Int = 0
    public var hasHeading = true
    public var hasSpeed = true
    public var trackingIssue: TrackingIssue?
    public var rejectedObservation: RejectedObservation?

    public func isFresh(at date: Date) -> Bool {
        let age = date.timeIntervalSince(observedAt)
        return (-60...120).contains(age)
    }
    public func hasReliablePosition(at date: Date) -> Bool { isFresh(at: date) && trackingIssue == nil }
    public var speedLabel: String { hasSpeed ? "\(Int(speed)) km/h" : AppText.text("速度未提供") }
    public func trackingLabel(at date: Date) -> String? {
        if !isFresh(at: date) { return AppText.text("定位已延遲") }
        switch trackingIssue {
        case .missing: return AppText.text("訊號暫缺，保留最後位置")
        case .rejected: return AppText.text("定位跳動，等待確認")
        case nil: return aligned ? nil : AppText.text("原始 GPS · 軌跡未確認")
        }
    }
    public var statusLabel: String {
        AppText.text(["0": "營運中", "1": "事故", "2": "車輛故障", "3": "交通壅塞",
         "4": "緊急狀況", "5": "加油中"][status] ?? "狀態未提供")
    }
}

public enum TrackingIssue: Sendable { case missing, rejected }
public struct RejectedObservation: Sendable {
    public let coordinate: Coordinate
    public let observedAt: Date
}

public struct StopReference: Sendable {
    public let stopID: String
    public let sequence: Int
}

public struct TransitMetadata: Sendable {
    public var metro = MetroNetwork.empty
    public var rail = RailNetwork.empty
    public var officialTravelTimes = OfficialTravelTimes()
    /// Departures and headways as read; `applySchedules` puts them on the routes.
    var schedules = BusSchedules()
    public private(set) var revision = UUID()
    /// The cities whose timetables have been added to the home region's catalog.
    public private(set) var cities: Set<String> = []
    public var routes: [String: BusRoute] = [:]
    public var parents: [String: BusRoute] = [:]
    public var stops: [String: BusStop] = [:]
    public var stations: [String: Station] = [:]
    public var paths: [String: [StopReference]] = [:]
    public var providers: [String: String] = [:]
    /// Each timetabled city's bus fares, by its source.
    var cityFares: [String: CityBusFares] = [:]
    public var englishProviders: [String: String] = [:]
    public var lines: [String: RouteLine] = [:]
    public var directionalLines: [String: RouteLine] = [:]
    public var journeys: [String: RouteJourney] = [:]
    public var routeCatalog = RouteCatalog()
    public var stationSearch = StationSearchIndex()
    /// The stops of each route, for routes without a path of their own: looking through every stop of the country for
    /// them took a millisecond, dozens of times whenever the buses moved. Used while it covers all of `stops`.
    private var stopsByRoute: [String: [String]] = [:], indexedStops = 0

    public init() {}
    static func byRoute(_ stops: [String: BusStop]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for (id, stop) in stops { result[stop.routeID, default: []].append(id) }
        return result
    }
    mutating func useStopIndex(_ index: [String: [String]]) { stopsByRoute = index; indexedStops = stops.count }
    public func route(_ id: String) -> BusRoute? { routes[id] ?? parents[id] }
    /// The bus that calls at a stop. Taipei's stops name the route all its variants share; where the counties and the
    /// coaches number each variant, a stop names its own.
    public func route(at stop: BusStop) -> BusRoute? { parents[stop.routeID] ?? routes[stop.routeID] }
    public func line(_ id: String, direction: String? = nil) -> RouteLine? {
        let parent = route(id)?.parentID ?? id
        if let direction {
            // Some single-direction subroutes publish their sole shape as GoBack=0 for both trip directions.
            // Their exact subroute shape still takes precedence over a parent fallback.
            return directionalLines["sub:\(id):\(direction)"] ?? lines["sub:\(id)"] ??
                directionalLines["route:\(parent):\(direction)"] ?? lines["route:\(parent)"]
        }
        return lines["sub:\(id)"] ?? lines["route:\(parent)"]
    }
    public func orderedStops(routeID: String, direction: String) -> [BusStop] {
        let parent = route(routeID)?.parentID ?? routeID
        let rows: [BusStop]
        if let path = paths[routeID], !path.isEmpty {
            rows = path.compactMap { reference in
                guard var stop = stops[reference.stopID] else { return nil }
                stop.sequence = reference.sequence
                return stop
            }
        } else if indexedStops == stops.count { rows = stopsByRoute[parent]?.compactMap { stops[$0] } ?? [] }
        else { rows = stops.values.filter { $0.routeID == parent } }
        // Variants count their stops alike: the same order every time.
        return rows.filter { $0.direction == direction }.sorted { $0.sequence == $1.sequence ? $0.id < $1.id : $0.sequence < $1.sequence }
    }
    public func journey(routeID: String, direction: String) -> RouteJourney? { journeys["\(routeID):\(direction)"] }
    /// Another source's routes and stops, before the catalog is rebuilt. Ids already defined stay as they
    /// are; a stop at a station this catalog has joins that station, which keeps its name and position.
    mutating func absorb(_ other: TransitMetadata) {
        func add<Value>(_ values: [String: Value], to target: inout [String: Value]) {
            target.merge(values) { current, _ in current }
        }
        add(other.routes, to: &routes); add(other.paths, to: &paths); schedules.add(other.schedules)
        add(other.cityFares, to: &cityFares); add(other.providers, to: &providers); add(other.englishProviders, to: &englishProviders)
        add(other.lines, to: &lines); add(other.directionalLines, to: &directionalLines)
        let added = Set(other.stops.keys.filter { stops[$0] == nil })
        add(other.stops, to: &stops)
        for station in other.stations.values {
            let stopIDs = station.stopIDs.filter(added.contains)
            guard var current = stations[station.id] else {
                var joined = station; joined.stopIDs = stopIDs
                if !stopIDs.isEmpty { stations[station.id] = joined }
                continue
            }
            guard !stopIDs.isEmpty else { continue }
            current.stopIDs += stopIDs
            for name in station.searchNames where !current.searchNames.contains(name) { current.searchNames.append(name) }
            if current.englishName.isEmpty { current.englishName = station.englishName }
            stations[station.id] = current
        }
    }
    /// This catalog with another city's, both already complete: nothing of either is worked out again but the lists
    /// that name them all.
    public func adding(_ city: TransitMetadata, id: String) -> TransitMetadata { adding([(id, city)]) }
    /// Several at once, so that the lists are made once.
    public func adding(_ added: [(id: String, value: TransitMetadata)]) -> TransitMetadata {
        let added = added.filter { !cities.contains($0.id) }
        guard !added.isEmpty else { return self }
        var result = self; result.revision = UUID()
        for (id, city) in added {
            result.cities.insert(id); result.absorb(city)
            result.journeys.merge(city.journeys) { current, _ in current }
        }
        result.rebuildRouteCatalog()
        // A city's ids are its own, so its index can be used as it is.
        let apart = result.stations.count == stations.count + added.reduce(0) { $0 + $1.value.stations.count }
        result.stationSearch = apart ? stationSearch.joined(with: added.map(\.value.stationSearch)) : StationSearchIndex(stations: Array(result.stations.values))
        return result
    }
    public mutating func rebuildJourneys() {
        journeys = [:]
        for route in routes.values {
            for direction in ["0", "1"] {
                guard let line = line(route.id, direction: direction) else { continue }
                if let journey = RouteJourney.build(stops: orderedStops(routeID: route.id, direction: direction),
                    line: line, stations: stations) { journeys["\(route.id):\(direction)"] = journey }
            }
        }
    }
}

public struct EstimateFeed: Sendable {
    public let seconds: [String: Int]
    public let updatedAt: Date?
    public var error: String?
    public init(seconds: [String: Int] = [:], updatedAt: Date? = nil, error: String? = nil) {
        self.seconds = seconds; self.updatedAt = updatedAt; self.error = error
    }

    public func value(routeID: String, stopID: String, at date: Date) -> Int? {
        guard error == nil, let updatedAt,
              (-60...120).contains(date.timeIntervalSince(updatedAt)) else { return nil }
        guard let value = seconds["\(routeID):\(stopID)"] else { return nil }
        if value < 0 { return value }
        // The published estimate belongs to the source timestamp, not the latest HTTP request.
        let elapsed = max(0, Int(date.timeIntervalSince(updatedAt).rounded(.down)))
        return max(0, value - elapsed)
    }
    /// Several sources' feeds, each published at its own time, as one. Countdowns move to the newest source
    /// time so they still count down from one time. A source that failed, or that is more than two minutes
    /// behind the newest (its countdowns would already be stale), is left out; the result fails only when
    /// every source did, and keeps the first one's last values as a single feed does.
    public static func combining(_ parts: [EstimateFeed]) -> EstimateFeed {
        guard parts.count > 1 else { return parts.first ?? EstimateFeed() }
        let usable = parts.filter { $0.error == nil && $0.updatedAt != nil }
        guard let newest = usable.compactMap(\.updatedAt).max() else { return parts[0] }
        var seconds: [String: Int] = [:]
        for part in usable {
            let behind = Int(newest.timeIntervalSince(part.updatedAt!).rounded(.down))
            guard behind <= 120 else { continue }
            seconds.merge(part.seconds.mapValues { $0 < 0 ? $0 : max(0, $0 - behind) }) { current, _ in current }
        }
        return EstimateFeed(seconds: seconds, updatedAt: newest)
    }
    public static func label(_ seconds: Int?, at date: Date = Date()) -> String {
        guard let seconds else { return AppText.text("暫無預估") }
        if seconds < 0 {
            return AppText.text([-1: "尚未發車", -2: "交管不停靠", -3: "末班已過", -4: "今日未營運"][seconds] ?? "暫無預估")
        }
        if let clock = WaitClock.label(after: Double(seconds), at: date) { return clock }
        return seconds <= 60 ? AppText.text("1 分鐘內") : AppText.text("%@ 分鐘", max(1, seconds / 60))
    }
}

public struct TransitSnapshot: Sendable {
    public var vehicles: [BusVehicle]
    public var sourceUpdatedAt: Date?
    public var receivedAt: Date?
    public var vehicleError: String?
    public var estimates: EstimateFeed
    public var revision: Int
    public init(vehicles: [BusVehicle] = [], sourceUpdatedAt: Date? = nil,
                receivedAt: Date? = nil, vehicleError: String? = nil,
                estimates: EstimateFeed = EstimateFeed(), revision: Int = 0) {
        self.vehicles = vehicles; self.sourceUpdatedAt = sourceUpdatedAt; self.receivedAt = receivedAt
        self.vehicleError = vehicleError; self.estimates = estimates; self.revision = revision
    }
}

/// Official ETA is for a route at a stop. Nearby vehicle IDs are a separate GPS observation.
public struct VehicleApproach: Identifiable, Sendable {
    public var id: String { vehicle.id }
    public let vehicle: BusVehicle
    public let alongDistance: Double?
    public let directDistance: Double
}

public struct StationArrival: Identifiable, Sendable {
    /// Metro services of one line share its `routeID`, so 往頂埔 and 往亞東醫院 were one row to a list
    /// and the second was drawn as a copy of the first. The service tells them apart.
    public var id: String { "\(stop.mode == .bus ? stop.routeID : stop.serviceID):\(stop.direction)" }
    public let stop: BusStop
    public let route: BusRoute?
    public let estimateSeconds: Int?
    /// From the timetable, in a city whose buses report nothing.
    public var scheduled: ScheduledArrival? = nil
    public let approaches: [VehicleApproach]
    /// Seconds until the next one, however it is known.
    public var nextSeconds: Int? { scheduled?.seconds.map { Int($0) } ?? estimateSeconds.flatMap { $0 >= 0 ? $0 : nil } }
    public var busLabel: String { scheduled?.label ?? EstimateFeed.label(estimateSeconds) }
    public var nearbyVehicles: [BusVehicle] { approaches.map(\.vehicle) }

    public static func rows(station: Station, metadata: TransitMetadata,
                            snapshot: TransitSnapshot, now: Date) -> [StationArrival] {
        var seen = Set<String>()
        // A train that runs only late at night (「往機場第一航廈」) has no row while others of its line go the same way;
        // once none does, the line has one row that says so.
        var shown = Set<String>()
        let running = Dictionary(station.stopIDs.compactMap { metadata.stops[$0] }.filter { $0.mode.isMetro }.map { stop in
            (stop.id, metadata.metro.isOperating(routeID: stop.serviceID, direction: stop.direction, stationID: station.id, at: now))
        }, uniquingKeysWith: { a, _ in a })
        let open = Set(running.filter(\.value).keys.compactMap { metadata.stops[$0].map { $0.routeID + ":" + $0.direction } })
        let stopIDs = station.stopIDs.filter { id in
            guard let runs = running[id], let stop = metadata.stops[id] else { return true }
            let line = stop.routeID + ":" + stop.direction
            return runs || !open.contains(line) && shown.insert(line).inserted
        }
        return stopIDs.compactMap { id -> StationArrival? in
            guard let stop = metadata.stops[id], seen.insert("\(stop.mode == .bus ? stop.routeID : stop.serviceID):\(stop.direction)").inserted else { return nil }
            let buses = snapshot.vehicles.compactMap { bus -> VehicleApproach? in
                guard bus.parentRouteID == stop.routeID, bus.direction == stop.direction,
                      bus.hasReliablePosition(at: now) else { return nil }
                let path = metadata.paths[bus.routeID]
                guard path == nil || path!.isEmpty || path!.contains(where: { $0.stopID == id }) else { return nil }
                let progress = metadata.journey(routeID: bus.routeID, direction: bus.direction)?.progress(stopID: id, vehicle: bus, at: now)
                if let progress, progress.distance < -20 { return nil }
                return VehicleApproach(vehicle: bus, alongDistance: progress.map { max(0, $0.distance) },
                                       directDistance: bus.rawCoordinate.distance(to: station.coordinate))
            }.sorted {
                if ($0.alongDistance != nil) != ($1.alongDistance != nil) { return $0.alongDistance != nil }
                return ($0.alongDistance ?? $0.directDistance) < ($1.alongDistance ?? $1.directDistance)
            }
            return StationArrival(stop: stop, route: stop.mode == .bus ? metadata.route(at: stop) : metadata.routes[stop.serviceID],
                                  estimateSeconds: snapshot.estimates.value(routeID: stop.routeID, stopID: id, at: now),
                                  scheduled: metadata.scheduledArrival(stop, at: now, unless: snapshot.estimates),
                                  approaches: Array(buses.prefix(2)))
        }.sorted {
            let a = $0.nextSeconds ?? Int.max, b = $1.nextSeconds ?? Int.max
            return a == b ? $0.id < $1.id : a < b
        }
    }
}

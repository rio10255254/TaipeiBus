import SwiftUI
import Combine
import UIKit
import TransitCore

// Scenes for the screenshots and the native tests; none of this is in a released app.
extension TransitAppModel {
#if DEBUG
    func auditReceiveSnapshot(_ value: TransitSnapshot) {
        var next = value; next.revision = snapshot.revision+1
        applySnapshot(next)
    }
    func auditNavigation(metadata: TransitMetadata, snapshot: TransitSnapshot, at date: Date) {
        self.metadata = metadata; self.snapshot = snapshot; busArrivals = snapshot.estimates
        arrivalForecast.ingest(snapshot.vehicles,metadata:metadata,at:date,estimates:snapshot.estimates)
        planner.updateSnapshot(snapshot,forecast:arrivalForecast)
    }
    func auditAlternative(_ option: JourneyOption, snapshot: TransitSnapshot) -> Bool {
        // Every real refresh carries a new revision, which is how remembered durations are told apart.
        var next = snapshot; next.revision = self.snapshot.revision + 1
        self.snapshot = next; planner.updateSnapshot(next)
        guard let origin = planner.origin else { return false }
        return assessedAlternative(option, from: origin, at: Date()) != nil
    }
    /// Puts an assessed offer on screen, as a finished comparison does.
    func auditOffer(_ option: JourneyOption) {
        guard let origin = planner.origin else { return }
        isActive = true
        journeySuggestion = assessedAlternative(option, from: origin, at: Date())
    }
    func markLiveSettingsPreview() {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--preview-live-update"), !metadata.stations.isEmpty, liveSettings.revision >= 1,
              let index = arguments.firstIndex(of: "--preview-capture"), arguments.indices.contains(index + 1),
              let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let aliases = metadata.stationSearch.search("內湖月台", near: .taipei, vocabulary: vocabulary)
        let data: [String: Any] = [
            "token": arguments[index + 1], "pid": ProcessInfo.processInfo.processIdentifier,
            "content_revision": liveSettings.revision, "accent": liveSettings.appearance.accentColor,
            "search_label": liveSettings.text("搜尋目的地"), "station_label": liveSettings.text("公車站牌"),
            "alias_stations": aliases.map { ["id": $0.id, "name": $0.name] },
            "location_ready": location.usableCoordinate != nil,
            "first_location_milliseconds": location.firstUsableMilliseconds ?? -1,
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "fixture": true
        ]
        if let bytes = try? JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted, .sortedKeys]) {
            try? bytes.write(to: directory.appendingPathComponent("live-settings-state.json"), options: .atomic)
        }
    }

    // Simulator-only launch arguments let cloud builds capture real-data map states.
    // Release builds have no preview selection behavior.
    func applyPreviewSelection() {
        guard !previewSelectionApplied else { return }
        let arguments = ProcessInfo.processInfo.arguments
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        if arguments.contains("--preview-metro-fixture") {
            previewSelectionApplied = true
            Task { [weak self] in _ = await self?.prepareMetroFixture() }
            return
        }
        if arguments.contains("--preview-mixed-planning") {
            previewSelectionApplied = true
            Task { [weak self] in await self?.prepareMixedPlanningFixture() }
            return
        }
        if arguments.contains("--preview-youbike-planning") {
            previewSelectionApplied = true
            let emptied = arguments.contains("--preview-youbike-empty")
            Task { [weak self] in await self?.prepareCyclingFixture(emptyPickup: emptied) }
            return
        }
        if arguments.contains("--preview-walking-guidance") {
            previewSelectionApplied = true
            previewNotice = "介面驗證用資料 · 非即時車輛"
            Task { [weak self] in
                guard let self else { return }
                await planner.prepareWalkingPreview()
                if planner.selected != nil { showWalkOnMap(0) }
                // Walks to the places named in metres along the path, in steps a rider could take, and waits at each.
                guard let stops = value(after: "--test-turns") ?? value(after: "--test-walk-at"), let road = planner.selected?.walks.first?.road else { return }
                var walked = 0.0
                for meters in stops.split(separator: ",").compactMap({ Double($0) }) {
                    while walked < meters {
                        walked = min(meters, walked + 40)
                        location.pinForTest(road.sample(fraction: walked / road.length).0)
                        try? await Task.sleep(for: .seconds(3))
                    }
                    for _ in 0..<4 {
                        try? await Task.sleep(for: .seconds(4))
                        location.pinForTest(road.sample(fraction: walked / road.length).0)
                    }
                }
            }
            return
        }
        if arguments.contains("--city-fleet-fixture") {
            previewSelectionApplied = true
            previewNotice = "2500 輛壓力測試資料"
            updateCityFixture(tick: 0)
            cityFixtureTask = Task { [weak self] in
                var tick = 0
                while !Task.isCancelled {
                    let seconds = arguments.contains("--continuous-gps-fixture") ? 5.0 : 2.0
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    guard let self, self.isActive else { return }
                    tick += 1; self.updateCityFixture(tick: tick)
                }
            }
        } else if let id = value(after: "--preview-station"), let station = metadata.stations[id] {
            selectStation(station); previewSelectionApplied = true
        } else if let name = value(after: "--preview-route"), let result = metadata.routeCatalog.search(name).first {
            selectRoute(result.route, direction: value(after: "--preview-direction") ?? "0", variantOnly: result.matchedVariant != nil)
            previewSelectionApplied = true
        } else if let text = value(after: "--preview-route-search") {
            mode = .routes; query = text; previewSelectionApplied = true
        } else if arguments.contains("--preview-place-audit") {
            previewSelectionApplied = true
            Task { await auditPlaces(token: value(after: "--preview-capture") ?? "", group: value(after: "--preview-audit-group") ?? "transit") }
            return
        } else if arguments.contains("--preview-neihu-planning") {
            guard let station = metadata.stationSearch.search("內湖站", near: Coordinate(latitude: 25.0837, longitude: 121.5947)).first else { return }
            if arguments.contains("--test-stand-at-origin") { location.pinForTest(station.coordinate) }
            planner.setOrigin(TravelPlace(name: station.name, address: station.bearingLabel, coordinate: station.coordinate, englishName: station.englishName), metadata: metadata)
            let target = Coordinate(latitude: 25.0416, longitude: 121.5438)
            let english = metadata.stationSearch.search("捷運忠孝復興站", near: target).first?.englishName
            planner.setDestination(TravelPlace(name: "忠孝復興站", address: "", coordinate: target, englishName: english), metadata: metadata, currentLocation: nil)
            previewSelectionApplied = true
        } else if let text = value(after: "--preview-trip") {
            // 「name,latitude,longitude;name,latitude,longitude」, leaving at `--preview-depart` o'clock next.
            let places = text.split(separator: ";").compactMap { row -> TravelPlace? in
                let parts = row.split(separator: ",").map(String.init)
                guard parts.count == 3, let latitude = Double(parts[1]), let longitude = Double(parts[2]) else { return nil }
                return TravelPlace(name: parts[0], address: "", coordinate: Coordinate(latitude: latitude, longitude: longitude), englishName: nil)
            }
            guard places.count == 2 else { return }
            previewSelectionApplied = true
            if arguments.contains("--test-stand-at-origin") { location.pinForTest(places[0].coordinate) }
            if let hour = value(after: "--preview-depart").flatMap({ Int($0) }) {
                var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "Asia/Taipei")!
                planner.schedule(calendar.nextDate(after: Date(), matching: DateComponents(hour: hour, minute: 0), matchingPolicy: .nextTime))
            }
            planner.setOrigin(places[0], metadata: metadata)
            planner.setDestination(places[1], metadata: metadata, currentLocation: nil)
        } else if arguments.contains("--preview-station-walk-fixture") {
            if let station = metadata.stations.values.filter({
                (200...800).contains($0.coordinate.distance(to: .taipei)) && !oppositeStations(to: $0).isEmpty
            }).min(by: { $0.coordinate.distance(to: .taipei) < $1.coordinate.distance(to: .taipei) }) {
                selectStation(station); previewSelectionApplied = true
            }
        } else if arguments.contains("--preview-route-stop-fixture") || arguments.contains("--preview-boarding-fixture") || arguments.contains("--preview-browse-fixture") {
            previewSelectionApplied = true
            let captureToken = value(after: "--preview-capture")
            Task { [weak self] in
                guard let self else { return }
                let ready = await self.prepareBoardingFixture(track: arguments.contains("--preview-track-next"),
                    transfer: arguments.contains("--preview-transfer-fixture"), cooperated: arguments.contains("--preview-cooperated-fixture"),
                    browse: arguments.contains("--preview-browse-fixture"))
                if let token = captureToken, ready,
                   let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                    try? Data(token.utf8).write(to: directory.appendingPathComponent("transit-preview-ready"), options: .atomic)
                }
                if !ready { self.previewSelectionApplied = false }
            }
            return
        } else if arguments.contains("--preview-journey-search") {
            previewSelectionApplied = true
        } else if let name = value(after: "--preview-destination") {
            previewSelectionApplied = true
            let origin = Coordinate.taipei
            planner.useLocation(origin, metadata: metadata)
            if let id = value(after: "--preview-origin-station"), let station = metadata.stations[id] {
                planner.setOrigin(TravelPlace(name: station.name, address: station.bearingLabel, coordinate: station.coordinate, englishName: station.englishName), metadata: metadata)
            }
            Task {
                let search = PlaceSearch()
                if let place = try? await search.resolve(text: name) {
                    planner.setDestination(place, metadata: metadata, currentLocation: origin)
                }
            }
        } else if let name = value(after: "--preview-vehicle-route") {
            let vehicles = snapshot.vehicles.filter {
                (name == "__live__" || $0.routeName == name) && $0.isFresh(at: Date())
            }
            let moving = vehicles.filter { $0.speed >= 5 && metadata.line($0.routeID, direction: $0.direction) != nil }
            if let vehicle = (moving.isEmpty ? vehicles : moving)
                .min(by: { $0.coordinate.distance(to: .taipei) < $1.coordinate.distance(to: .taipei) }) {
                selectVehicle(vehicle); previewSelectionApplied = true
            }
        }
        if arguments.contains("--preview-destination") { return }
        let requestedSelection = ["--preview-station", "--preview-route", "--preview-route-search", "--preview-journey-search", "--preview-vehicle-route"]
            .contains(where: { arguments.contains($0) })
        // A unique capture token prevents cloud screenshots from racing live-feed preparation.
        if (!requestedSelection || previewSelectionApplied), let token = value(after: "--preview-capture"),
           let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? Data(token.utf8).write(to: directory.appendingPathComponent("transit-preview-ready"), options: .atomic)
        }
    }

    private func updateCityFixture(tick: Int) {
        let now = Date()
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Taipei"); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let timestamp = formatter.string(from: now)
        var fixtureMetadata = TransitMetadata()
        for row in 0..<50 {
            let latitude = 25.015 + Double(row) * 0.0015
            fixtureMetadata.lines["route:CITY-\(row)"] = RouteLine(coordinates: [
                Coordinate(latitude: latitude, longitude: 121.44), Coordinate(latitude: latitude, longitude: 121.64)])
        }
        let rows: [[String: Any]] = (0..<2500).map { index in
            let latitude = 25.015 + Double(index / 50) * 0.0015
            let distance = ProcessInfo.processInfo.arguments.contains("--continuous-gps-fixture") ? 0.00006 : 0.000025
            let longitude = 121.45 + Double(index % 50) * 0.003 + Double(tick) * distance
            return ["BusID": "CITY-\(index)", "CarID": "CITY-\(index)", "RouteID": "CITY-\(index / 50)", "GoBack": "0",
                    "Latitude": latitude, "Longitude": longitude, "Azimuth": 90, "Speed": 5,
                    "DutyStatus": "1", "BusStatus": "0", "CarType": "1", "DataTime": timestamp]
        }
        let payload: [String: Any] = ["EssentialInfo": ["UpdateTime": timestamp], "BusInfo": rows]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let decoded = try? FeedDecoder.vehicles(data, metadata: fixtureMetadata,
                    previous: snapshot.vehicles.filter { $0.plate.hasPrefix("CITY-") }, now: now) else { return }
        snapshot = TransitSnapshot(vehicles: decoded.vehicles, sourceUpdatedAt: now, receivedAt: now,
                                   estimates: EstimateFeed(), revision: snapshot.revision + 1)
    }
    func markJourneyPreviewReady() {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--preview-destination"), !planner.planning, !planner.checkingWalks,
              planner.selected != nil, let index = arguments.firstIndex(of: "--preview-capture"),
              arguments.indices.contains(index + 1),
              let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        if arguments.contains("--preview-journey-start"), !planner.started {
            planner.begin()
            if let step = arguments.firstIndex(of: "--preview-journey-step"), arguments.indices.contains(step + 1),
               let count = Int(arguments[step + 1]), count > 0 {
                for _ in 0..<min(count, planner.steps.count) { planner.advance() }
            }
        }
        guard !arguments.contains("--preview-journey-start") || planner.started, let option = planner.selected else { return }
        let phase: String
        if !planner.started { phase = "planning" }
        else {
            switch planner.currentStep {
            case .walk(_)?: phase = "walking"
            case .ride(_)?: phase = "riding"
            case nil: phase = "arrived"
            }
        }
        let state: [String: Any] = [
            "token": arguments[index + 1], "phase": phase, "started": planner.started,
            "destination": planner.destination?.name ?? "", "using_location": planner.usingLocation,
            "origin": planner.origin?.name ?? "",
            "rides": option.rides.map { ["route": $0.route.displayName, "direction": $0.direction,
                                        "boarding": $0.boarding.name, "alighting": $0.alighting.name,
                                        "boarding_eta_seconds": snapshot.estimates.value(routeID: $0.route.parentID, stopID: $0.boarding.id, at: Date()).map { String($0) } ?? "unknown"] },
            "walks": option.walks.map { ["verified": $0.verified, "points": $0.coordinates.count,
                                        "distance": $0.distance ?? -1, "seconds": $0.duration ?? -1] as [String: Any] }
        ]
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("transit-preview-journey.json"), options: .atomic)
        }
        try? Data(arguments[index + 1].utf8).write(to: directory.appendingPathComponent("transit-preview-ready"), options: .atomic)
    }

    private func auditPlaces(token: String, group: String) async {
        guard let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let search = PlaceSearch()
        search.setRules(vocabulary: vocabulary, settings: liveSettings.search, revision: liveSettings.revision)
        var results: [[String: Any]] = []
        var failure: String?
        let queries: [String]
        switch group {
        case "expanded": queries = ["內湖捷運站", "我要去內湖站", "Neihu Station", "七張站", "南港展覽館站"]
        case "landmarks": queries = ["臺北車站", "臺北101", "台大", "三總", "小巨蛋"]
        case "addresses": queries = ["忠孝東路四段100號", "内湖站", "台北 內湖站"]
        default: queries = ["內湖站", "東湖站", "港墘站", "西門站"]
        }
        for query in queries {
            do {
                let hints = metadata.stationSearch.search(query, near: .taipei, limit: 4, vocabulary: vocabulary)
                search.setStationHints(hints)
                let places = try await search.find(text: query)
                let stations = metadata.stationSearch.search(query, near: .taipei, limit: 4)
                results.append(["query": query, "places": places.map { ["name": $0.name, "address": $0.address, "transit": $0.isTransitPlace ?? false, "latitude": $0.coordinate.latitude,
                    "longitude": $0.coordinate.longitude] as [String: Any] }, "stations": stations.map(\.name)])
                if places.isEmpty { failure = "Missing Apple results for \(query)" }
            } catch { failure = error.localizedDescription; break }
        }
        let result: [String: Any] = ["token": token, "group": group, "results": results, "error": failure ?? ""]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("place-search-audit.json"), options: .atomic)
        }
        try? Data(token.utf8).write(to: directory.appendingPathComponent("transit-preview-ready"), options: .atomic)
    }

    private func prepareMetroFixture() async -> Bool {
        guard let from = metadata.metro.stations.first(where: { $0.code == "BR19" }),
              let to = metadata.metro.stations.first(where: { $0.code == "BR10" }) else { return false }
        let noon = ISO8601DateFormatter().date(from: "2026-10-08T04:00:00Z")!
        let network = metadata.metro
        let planned = await Task.detached(priority: .userInitiated) {
            var source = TransitMetadata(); network.attach(to: &source)
            return MultimodalPlanner(metadata: source).plan(from: from.coordinate, to: to.coordinate,
                maximumWalk: 200, limit: 3, at: noon).first
        }.value
        guard let trip = planned, let ride = trip.rides.first else { return false }
        let now = Date(), stamp = ISO8601DateFormatter().string(from: now)
        let pattern = metadata.metro.pattern(ride.route.id, direction: ride.direction)!
        let nextIndex = pattern.stationIDs.firstIndex(of: from.id)!
        let report: [String: Any] = ["id":"QA-TRAIN-01", "operatorID":"TRTC", "patternID":ride.route.id, "direction":ride.direction,
            "nextStationID":from.id, "destinationStationID":pattern.stationIDs.last!, "remainingSeconds":60,
            "observedAt":stamp, "atPlatform":false]
        let arrival: [String: Any] = ["stationID":from.id,"patternID":ride.route.id,"direction":ride.direction,
            "destinationStationID":pattern.stationIDs.last!,"trainID":"QA-TRAIN-01","seconds":60,"observedAt":stamp]
        guard nextIndex > 0, let bytes = try? JSONSerialization.data(withJSONObject:["schema":1,"source":"Taipei Metro authorized API","trains":[report],"arrivals":[arrival]]),
              let packet = try? MetroRealtime(data: bytes, network: metadata.metro, at: now) else { return false }
        metroRealtime = packet; metroRevision += 1
        snapshot.estimates = packet.applying(to: snapshot.estimates, network: metadata.metro, at: now)
        planner.updateSnapshot(snapshot, forecast: arrivalForecast)
        considerJourneyAlternative()
        planner.prepareBoardingPreview(trip, started: !ProcessInfo.processInfo.arguments.contains("--preview-route-only"))
        selectedTrainID = "QA-TRAIN-01"
        previewNotice = "介面驗證用資料 · 非即時列車"
        focus = .journey(trip.rides.flatMap(\.coordinates)); focusRevision += 1
        return true
    }

    private func prepareMixedPlanningFixture() async {
        let source = metadata
        guard let startStation = source.metro.stations.first(where:{ $0.code == "BR19" }),
              let endStation = source.metro.stations.first(where:{ $0.code == "BL12" }) else {
            previewSelectionApplied = false; return
        }
        let date = ISO8601DateFormatter().date(from:"2026-10-09T04:00:00Z")!
        planner.fixtureClock = date
        let trips = await Task.detached(priority:.userInitiated) {
            MultimodalPlanner(metadata:source).plan(from:startStation.coordinate,to:endStation.coordinate,maximumWalk:800,limit:36,at:date)
        }.value
        let mixed = trips.first { $0.rides.contains { $0.route.mode == .bus } && $0.rides.contains { $0.route.mode != .bus } }
        let rail = trips.first { $0.rides.allSatisfy { $0.route.mode != .bus } }
        let bus = trips.first { $0.rides.allSatisfy { $0.route.mode == .bus } }
        debugActions.append("mixed-planner:\(trips.count):mixed\(mixed != nil):rail\(rail != nil):bus\(bus != nil)")
        guard let mixed, let rail, let bus else { return }
        previewNotice = "介面驗證用行程 · 非即時班次"
        snapshot = TransitSnapshot(); planner.updateSnapshot(snapshot)
        var choices = [mixed,rail,bus]
        if ProcessInfo.processInfo.arguments.contains("--preview-many-options") {
            var families = Set(choices.map(\.familyID))
            for trip in trips where families.insert(trip.familyID).inserted {
                choices.append(trip); if choices.count == 8 { break }
            }
        }
        planner.prepareRouteChoicesPreview(choices,
            from:TravelPlace(name:startStation.name,address:"",coordinate:startStation.coordinate,englishName:startStation.englishName),
            to:TravelPlace(name:endStation.name,address:"",coordinate:endStation.coordinate,englishName:endStation.englishName))
        if ProcessInfo.processInfo.arguments.contains("--preview-taxi") { planner.addTaxiPreview() }
        if ProcessInfo.processInfo.arguments.contains("--preview-later") {
            // The coming noon at least three hours from now: everything runs then, at whatever hour the test does.
            let soonest = Date().addingTimeInterval(3 * 3_600), past = BusServiceWindow.secondsOfDay(at: soonest)
            let noon = soonest.addingTimeInterval((past > 43_200 ? 129_600 : 43_200) - past)
            planner.fixtureClock = noon; planner.schedule(noon)
        }
        if ProcessInfo.processInfo.arguments.contains("--preview-journey-suggestion"),
           var active = planner.options.first, var alternative = planner.options.dropFirst().first {
            let point = location.usableCoordinate ?? Coordinate(latitude:25.0377,longitude:121.56)
            func access(_ leg: WalkingLeg, seconds: Double) -> WalkingLeg {
                var result = WalkingLeg(from:point,to:leg.to,coordinates:[point,leg.to],distance:1500,duration:seconds)
                result.road = RouteLine(coordinates:result.coordinates); return result
            }
            active.walks[0] = access(active.walks[0], seconds:1800)
            alternative.walks[0] = access(alternative.walks[0], seconds:300)
            let origin = TravelPlace(name:"目前位置",address:"",coordinate:point,englishName:"Current location")
            let destination = TravelPlace(name:endStation.name,address:"",coordinate:endStation.coordinate,englishName:endStation.englishName)
            planner.auditLoadChoices([active,alternative],from:origin,to:destination)
            planner.select(active); planner.begin()
            journeySuggestion = JourneySuggestion(option:alternative,origin:origin,activeID:active.id,activeStep:0,
                createdAt:Date(),savedSeconds:300)
            return
        }
        let untouched = ProcessInfo.processInfo.arguments.contains("--preview-late-untouched")
        if untouched || ProcessInfo.processInfo.arguments.contains("--preview-late-recommendation"),
           var inspected = planner.options.first {
            // Deliberately slow first result, followed by real alternative transit chains.
            // These fixed interface timings do not claim to be current official departures.
            inspected.walks[0].duration = (inspected.walks[0].duration ?? 0) + 1800
            let later = Array(planner.options.dropFirst())
            planner.auditLoadChoices([inspected],
                from:TravelPlace(name:startStation.name,address:"",coordinate:startStation.coordinate),
                to:TravelPlace(name:endStation.name,address:"",coordinate:endStation.coordinate))
            if !untouched { planner.select(inspected) }
            planner.auditVerifyAdditionalChoices(later, delay:8)
        }
    }

    /// A cycling trip built from the bundled stations with explicitly simulated counts, so the
    /// YouBike interface can be checked without depending on what is standing in the street.
    private func prepareCyclingFixture(emptyPickup: Bool) async {
        if bikeNetwork.stations.isEmpty { bikeNetwork = await service.bikeNetwork() }
        // Riding the whole way is about four kilometres here, and riding to the metro and
        // taking it is the obvious alternative: both appear, so both can be looked at.
        let start = Coordinate(latitude: 25.0405, longitude: 121.5600)
        let boarding = Coordinate(latitude: 25.0415, longitude: 121.5440)
        let finish = Coordinate(latitude: 25.0478, longitude: 121.5170)
        let bothEnds = ProcessInfo.processInfo.arguments.contains("--preview-youbike-dual")
        var destination = finish
        if bothEnds {
            guard let target = bikeNetwork.stations(near:Coordinate(latitude:25.0415,longitude:121.5070),radius:400,limit:1).first else {
                previewSelectionApplied = false; return
            }
            destination = target.coordinate
        }
        guard !bikeNetwork.stations(near: start, radius: 400, limit: 1).isEmpty else {
            previewSelectionApplied = false; return
        }
        let now = Date()
        func stocked(_ stations: [BikeStation], rentable: Int) -> [String: BikeDock] {
            Dictionary(uniqueKeysWithValues: stations.map { station in
                (station.id, BikeDock(stationID: station.id, rentable: rentable, returnable: 10,
                                      capacity: station.capacity, active: true, observedAt: now))
            })
        }
        var docks = stocked(bikeNetwork.stations(near: start, radius: 600, limit: 12), rentable: 9)
        for (id, dock) in stocked(bikeNetwork.stations(near: boarding, radius: 600, limit: 12), rentable: 6) { docks[id] = dock }
        for (id, dock) in stocked(bikeNetwork.stations(near: finish, radius: 600, limit: 12), rentable: 6) { docks[id] = dock }
        for (id, dock) in stocked(bikeNetwork.stations(near: destination, radius: 600, limit: 12), rentable: 6) { docks[id] = dock }
        // Held before the first counts arrive, so no search started by them can swap in another station.
        if emptyPickup { planner.holdsBikeStations = true }
        bikeAvailability = BikeAvailability(docks: docks, receivedAt: now)
        planner.updateBikes(network: bikeNetwork, availability: bikeAvailability)
        previewNotice = "介面驗證用行程 · 非即時車位"
        snapshot = TransitSnapshot(); planner.updateSnapshot(snapshot)
        let source = metadata
        let fixtureDate = ISO8601DateFormatter().date(from:"2026-10-09T04:00:00Z")!
        let trip = await Task.detached(priority: .userInitiated) {
            let choices = MultimodalPlanner(metadata: source).plan(from: boarding, to: finish, maximumWalk: 600, limit: 12, at: fixtureDate)
            return choices.first { $0.rides.count == 1 && $0.rides[0].route.mode != .bus } ?? choices.first
        }.value
        planner.prepareCyclingPreview(trip: trip,
            from: TravelPlace(name: "國父紀念館", address: "", coordinate: start, englishName: "Sun Yat-sen Memorial Hall"),
            to: TravelPlace(name: bothEnds ? "西門附近" : "臺北車站", address: "", coordinate: destination,
                englishName: bothEnds ? "Near Ximen" : "Taipei Main Station"), bothEnds: bothEnds)
        // The rider is on the way when the station they are heading to runs dry. Every offered
        // trip loses its station, so whichever one is opened shows the warning.
        if emptyPickup {
            var emptied = docks
            for pickup in planner.plannedPickupStations {
                emptied[pickup.id] = BikeDock(stationID: pickup.id, rentable: 0, returnable: 12,
                                              capacity: pickup.capacity, active: true, observedAt: now)
            }
            bikeAvailability = BikeAvailability(docks: emptied, receivedAt: now)
            planner.updateBikes(network: bikeNetwork, availability: bikeAvailability)
        }
        if ProcessInfo.processInfo.arguments.contains("--preview-youbike-stale") {
            let old = docks.mapValues { dock in
                BikeDock(stationID: dock.stationID, rentable: dock.rentable, returnable: dock.returnable,
                         capacity: dock.capacity, active: dock.active, observedAt: now.addingTimeInterval(-1800))
            }
            bikeAvailability = BikeAvailability(docks: old, receivedAt: now)
            planner.updateBikes(network: bikeNetwork, availability: bikeAvailability)
        }
    }

    private func prepareBoardingFixture(track: Bool, transfer: Bool = false, cooperated: Bool = false, browse: Bool = false) async -> Bool {
        var planningMetadata = metadata
        if cooperated {
            planningMetadata.routes = metadata.routes.filter { $0.value.name == "630" }
            planningMetadata.rebuildRouteCatalog()
        }
        let source = planningMetadata
        let now = ProcessInfo.processInfo.arguments.contains("--test-ai-ui")
            ? ISO8601DateFormatter().date(from: "2026-10-08T04:00:00Z")! : Date()
        // The fixture needs a scheduled ride to stand in for; after the last buses (a check run near
        // midnight in Taipei) it plans the same ride at midday instead of finding none.
        var taipei = Calendar(identifier: .gregorian); taipei.timeZone = TimeZone(identifier: "Asia/Taipei")!
        let midday = taipei.date(bySettingHour: 12, minute: 0, second: 0, of: now) ?? now
        let chosen = await Task.detached(priority: .userInitiated) { () -> TransitTrip? in
          for planningDate in [now, midday] {
            let metadata = source
        let network = TripPlanner(metadata: metadata)
        var chosen: TransitTrip?
        if transfer {
            let destinations = [Coordinate(latitude: 25.0838, longitude: 121.5942),
                Coordinate(latitude: 25.0478, longitude: 121.5172), Coordinate(latitude: 25.1362, longitude: 121.4598)]
            for destination in destinations {
                chosen = network.plan(from: .taipei, to: destination, maximumWalk: 800, limit: 80, at: planningDate).first { trip in
                    guard trip.rides.count == 2, let ride = trip.rides.first,
                          let pattern = metadata.journey(routeID: ride.route.id, direction: ride.direction),
                          let boarding = pattern.anchors.first(where: { $0.stop.id == ride.boarding.id }) else { return false }
                    return (boarding.match.along - pattern.anchors[0].match.along) * Double(pattern.direction) > 1_000
                }
                if chosen != nil { break }
            }
        } else {
        for route in metadata.variants(routeID: metadata.routeCatalog.search(cooperated ? "630" : "307").first?.route.id ?? "") {
            guard let journey = metadata.journey(routeID: route.id, direction: cooperated ? "1" : "0"), journey.anchors.count > 10 else { continue }
            let middle = journey.anchors.count / 2
            let trips = network.plan(from: journey.anchors[middle].stop.coordinate,
                to: journey.anchors[min(middle + 4, journey.anchors.count - 1)].stop.coordinate, maximumWalk: 20, at: planningDate)
            chosen = trips.first { trip in
                guard trip.rides.count == 1, let ride = trip.rides.first,
                      let pattern = metadata.journey(routeID: ride.route.id, direction: ride.direction),
                      let boarding = pattern.anchors.first(where: { $0.stop.id == ride.boarding.id }) else { return false }
                if cooperated && !metadata.routeIDs(serving: ride).contains(where: {
                    $0 != ride.route.id && metadata.routes[$0] != nil && metadata.journey(routeID: $0, direction: ride.direction) != nil
                }) { return false }
                return (boarding.match.along - pattern.anchors[0].match.along) * Double(pattern.direction) > 1_000
            }
            if chosen != nil { break }
        }
        }
            if chosen != nil { return chosen }
          }
          return nil
        }.value
        guard let trip = chosen, let ride = trip.rides.first,
              let journey = metadata.journey(routeID: ride.route.id, direction: ride.direction),
              let line = metadata.line(ride.route.id, direction: ride.direction),
              let boarding = journey.anchors.first(where: { $0.stop.id == ride.boarding.id }) else { return false }
        let date = Date()
        let alternate = metadata.routeIDs(serving: ride).sorted().first {
            $0 != ride.route.id && metadata.routes[$0] != nil && metadata.journey(routeID: $0, direction: ride.direction) != nil
        }
        if cooperated && alternate == nil { return false }
        let vehicleRouteID = cooperated ? alternate! : ride.route.id
        let vehicleJourney = metadata.journey(routeID: vehicleRouteID, direction: ride.direction) ?? journey
        let vehicleLine = metadata.line(vehicleRouteID, direction: ride.direction) ?? line
        let vehicleBoarding = vehicleJourney.anchors.first { $0.stop.id == ride.boarding.id } ?? boarding
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 28_800); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let integrity = ProcessInfo.processInfo.arguments.contains("--preview-arrival-integrity")
        let distances = integrity ? [100.0, 800, 2_400, 3_000] : ProcessInfo.processInfo.arguments.contains("--preview-route-stop-fixture") ? [100.0, 450, 900, 950, -180] : [100.0, 450, 900, 950]
        let rows = distances.enumerated().map { index, distance -> [String: Any] in
            let sample = vehicleLine.sample(fraction: (vehicleBoarding.match.along - distance * Double(vehicleJourney.direction)) / vehicleLine.length)
            return ["BusID": "TEST-0\(index + 1)", "CarID": "preview-\(index)", "RouteID": vehicleRouteID,
                "GoBack": ride.direction, "Latitude": sample.0.latitude, "Longitude": sample.0.longitude,
                "Speed": 25, "Azimuth": (sample.1 + (vehicleJourney.direction < 0 ? 180 : 0)).truncatingRemainder(dividingBy: 360),
                "BusStatus": "0", "DutyStatus": "0", "DataTime": formatter.string(from: date)]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["BusInfo": rows,
            "EssentialInfo": ["UpdateTime": formatter.string(from: date)]]),
              let result = try? FeedDecoder.vehicles(data, metadata: metadata, previous: [], now: date) else { return false }
        if integrity {
            // One moving bus with three genuine timed observations; the other buses have only one fix.
            arrivalForecast = VehicleArrivalForecast()
            for age in [180.0, 90] {
                let past = date.addingTimeInterval(-age)
                let sample = vehicleLine.sample(fraction: (vehicleBoarding.match.along -
                    (distances[2] + age * (600 / 180.0)) * Double(vehicleJourney.direction)) / vehicleLine.length)
                var row = rows[2]
                row["Latitude"] = sample.0.latitude; row["Longitude"] = sample.0.longitude
                row["Speed"] = 12
                row["Azimuth"] = (sample.1 + (vehicleJourney.direction < 0 ? 180 : 0)).truncatingRemainder(dividingBy: 360)
                row["DataTime"] = formatter.string(from: past)
                guard let bytes = try? JSONSerialization.data(withJSONObject: ["BusInfo": [row],
                    "EssentialInfo": ["UpdateTime": formatter.string(from: past)]]),
                      let history = try? FeedDecoder.vehicles(bytes, metadata: metadata, previous: [], now: past) else { return false }
                arrivalForecast.ingest(history.vehicles, metadata: metadata, at: past)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--preview-onboard-time-fixture") {
            for age in [90.0, 45] {
                let past = date.addingTimeInterval(-age)
                let sample = vehicleLine.sample(fraction: (vehicleBoarding.match.along -
                    (distances[0] + age * 5) * Double(vehicleJourney.direction)) / vehicleLine.length)
                var row = rows[0]
                row["Latitude"] = sample.0.latitude; row["Longitude"] = sample.0.longitude
                row["DataTime"] = formatter.string(from: past)
                guard let bytes = try? JSONSerialization.data(withJSONObject: ["BusInfo": [row],
                    "EssentialInfo": ["UpdateTime": formatter.string(from: past)]]),
                      let history = try? FeedDecoder.vehicles(bytes, metadata: metadata, previous: [], now: past) else { return false }
                arrivalForecast.ingest(history.vehicles, metadata: metadata, at: past)
            }
        }
        let estimates = EstimateFeed(seconds: Dictionary(uniqueKeysWithValues: trip.rides.map {
            ("\($0.route.parentID):\($0.boarding.id)", integrity ? 750 : 120)
        }), updatedAt: date)
        // The fixture itself must land even when --test-ai-ui already marked the session as a fixture,
        // which otherwise makes applySnapshot ignore every snapshot.
        previewNotice = nil
        applySnapshot(TransitSnapshot(vehicles: result.vehicles, sourceUpdatedAt: date, receivedAt: date,
                                      estimates: estimates, revision: snapshot.revision + 1))
        previewNotice = "介面驗證用資料 · 非即時車輛"
        if ProcessInfo.processInfo.arguments.contains("--preview-route-stop-fixture") {
            if let station = metadata.stations[ride.boarding.stationID] { selectStation(station) }
            return selectedStation != nil
        }
        if browse {
            if let bus = snapshot.vehicles.first(where: { $0.plate == "TEST-01" }) { selectVehicle(bus) }
            return true
        }
        planner.prepareBoardingPreview(trip)
        if track, let vehicle = BoardingGuide(ride: ride, metadata: metadata, snapshot: snapshot, at: date).approaches.first?.vehicle {
            trackApproachingVehicle(vehicle)
        }
        return true
    }
#endif
}

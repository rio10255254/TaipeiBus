import SwiftUI
import MapLibre
import CoreLocation
import MetalKit
import TransitCore

// What is on the map now: trains, bike docks, the trip's stops, the stations around.
extension NativeBusMap.Coordinator {
    func updateBikes(map: MLNMapView) {
        let visible = model.showsBikeStations
        map.style?.layer(withIdentifier: "bike-station-dots")?.isVisible = visible
        map.style?.layer(withIdentifier: "bike-station-counts")?.isVisible = visible
        guard visible else {
            let key = "off:\(model.bikeAvailability?.receivedAt.timeIntervalSince1970 ?? 0):\(model.planner.mapRevision):\(darkMode):\(Int(Date().timeIntervalSince1970 / 60))"
            if lastBikeKey != key {
                bikeSource?.shape = nil; lastBikeKey = key
                if model.planner.selected?.cycles == true { updateTripStops() }
            }
            return
        }
        let now = Date()
        // Counts change at most once a minute, and a stale count turns grey on its own.
        let key = "\(model.bikeNetwork.generatedAt):\(model.bikeAvailability?.receivedAt.timeIntervalSince1970 ?? 0):\(darkMode):\(Int(now.timeIntervalSince1970 / 60)):trip\(model.planner.mapRevision)"
        guard key != lastBikeKey else { return }
        lastBikeKey = key
        let features = model.bikeNetwork.stations.map { station -> MLNPointFeature in
            let dock = model.bikeAvailability?.dock(station.id)
            let supply = BikeSupply.level(dock, at: now)
            let feature = MLNPointFeature()
            feature.coordinate = station.coordinate.locationCoordinate
            feature.attributes = ["bikeStationID": station.id, "tint": Self.bikeTint(supply, dark: darkMode),
                                  "label": supply == .unknown || supply == .suspended ? "" : "\(dock?.rentable ?? 0)"]
            return feature
        }
        bikeSource?.shape = MLNShapeCollectionFeature(shapes: features)
        if model.planner.selected?.cycles == true { updateTripStops() }
    }
    private func updateRail(map: MLNMapView) {
        let network = model.railways.rail
        // Any trip or line in focus stands out against a paler railway, as with the metro.
        let dimmed = model.planner.selected != nil || model.selectedRoute != nil || model.selectedVehicleID != nil
        let key = "\(network.stations.count):\(darkMode):\(AppLanguage.current):\(dimmed)"
        guard key != lastRailKey, let style = map.style, railSource != nil else { return }
        lastRailKey = key
        func color(_ fast: Bool) -> String { RouteTint.railHex(highSpeed: fast, dark: darkMode) }
        railSource?.shape = MLNShapeCollectionFeature(shapes: network.lines.flatMap { line -> [MLNPolylineFeature] in
            (line.pieces.isEmpty ? [(structure: MetroStructure.ground, coordinates: line.coordinates)] : line.pieces).map { piece in
                var points = piece.coordinates.map(\.locationCoordinate)
                let feature = MLNPolylineFeature(coordinates: &points, count: UInt(points.count))
                let fast = line.operatorID == "THSR"
                feature.attributes = ["color": color(fast), "fast": fast, "structure": piece.structure.rawValue]; return feature
            }
        })
        // 高鐵 and 台鐵 under one roof share one name.
        let fast = network.stations.filter(\.isHighSpeed)
        railStationsSource?.shape = MLNShapeCollectionFeature(shapes: network.stations.map { station -> MLNPointFeature in
            let feature = MLNPointFeature(); feature.coordinate = station.coordinate.locationCoordinate
            let shared = !station.isHighSpeed && fast.contains { $0.name == station.name && $0.coordinate.distance(to: station.coordinate) < 500 }
            feature.attributes = ["stationID": station.id, "name": shared ? "" : station.localizedName, "major": station.isHighSpeed || station.rank <= 1,
                                  "color": color(station.isHighSpeed)]
            return feature
        })
        let opacity = NSExpression(forConstantValue: dimmed ? 0.3 : 1)
        // As with the metro, the ground line steps back under its viaduct close up.
        for (id, elevated) in [("rail-network-lines", 0.25), ("rail-network-ties", 0)] {
            func level(_ value: Double) -> [Any] { ["*", dimmed ? 0.3 : 1, ["match", ["get", "structure"], "elevated", value, 1]] }
            (style.layer(withIdentifier: id) as? MLNLineStyleLayer)?.lineOpacity = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 15.5, level(1), 16.5, level(elevated)])
        }
        (style.layer(withIdentifier: "rail-network-ties") as? MLNLineStyleLayer)?.lineColor = NSExpression(forConstantValue: darkMode ? UIColor(liveHex: "#1C1D20") : UIColor.white)
        for suffix in ["major", "minor"] {
            if let dots = style.layer(withIdentifier: "rail-station-dots-" + suffix) as? MLNCircleStyleLayer {
                dots.circleColor = NSExpression(forConstantValue: darkMode ? UIColor(liveHex: "#2A2C30") : UIColor.white)
                dots.circleOpacity = opacity; dots.circleStrokeOpacity = opacity
            }
            if let names = style.layer(withIdentifier: "rail-station-names-" + suffix) as? MLNSymbolStyleLayer {
                names.textColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#E6E8EB" : "#33363B"))
                names.textHaloColor = NSExpression(forConstantValue: darkMode ? UIColor(liveHex: "#1C1D20") : UIColor.white)
                names.isVisible = !dimmed
            }
        }
    }
    func updateMetro(map: MLNMapView) {
        updateRail(map: map)
        let network = model.railways.metro
        let focusLines = metroFocusLines
        let key = "\(network.generatedAt):\(network.stations.count):\(darkMode):\(AppLanguage.current):\(focusLines.sorted())"
        if key != lastMetroKey {
        lastMetroKey = key
        // Branches each show; what runs on the same track is drawn once.
        let lines = network.drawnPatterns.compactMap { pattern, _ -> [MLNPolylineFeature]? in
            guard let line = network.line(pattern.lineID) else { return nil }
            let color = RouteTint.mapHex(for: line.name, dark: darkMode)
            // Viaduct pieces step back under their 3D deck at close street zoom.
            let pieces = network.heightProfile(pattern)?.pieces(of: RouteLine(coordinates: pattern.coordinates))
                ?? [(MetroStructure.ground, pattern.coordinates)]
            return pieces.map { piece -> MLNPolylineFeature in
                var points = piece.coordinates.map(\.locationCoordinate)
                let feature = MLNPolylineFeature(coordinates: &points, count: UInt(points.count))
                feature.attributes = ["color": color, "structure": piece.structure.rawValue,
                                      "focus": focusLines.isEmpty || focusLines.contains(pattern.lineID)]; return feature
            }
        }.flatMap { $0 }
        metroSource?.shape = MLNShapeCollectionFeature(shapes: lines)
        // One stop per physical station: platforms of different lines sharing a name and
        // standing within a short walk are drawn as a single interchange.
        var groups: [(stations: [MetroStation], center: Coordinate)] = []
        for station in network.stations {
            if let index = groups.firstIndex(where: { $0.stations[0].name == station.name && $0.center.distance(to: station.coordinate) < 400 }) {
                groups[index].stations.append(station)
            } else { groups.append(([station], station.coordinate)) }
        }
        let stations = groups.map { group -> MLNPointFeature in
            let lead = group.stations[0]
            let stationLines = group.stations.compactMap { station in network.line(of: station) }
            let lineColors = stationLines.map { RouteTint.mapHex(for: $0.name, dark: darkMode) }
            let transfer = Set(lineColors).count > 1
            let feature = MLNPointFeature(); feature.coordinate = lead.coordinate.locationCoordinate
            feature.attributes = ["stationID": lead.id, "transfer": transfer,
                "name": AppLanguage.current == .english ? lead.englishName : lead.name,
                "rim": transfer ? (darkMode ? "#E6E8EB" : "#3A3D42") : lineColors.first ?? RouteTint.general,
                "focus": focusLines.isEmpty || stationLines.contains { focusLines.contains($0.id) }]
            return feature
        }
        metroStationsSource?.shape = MLNShapeCollectionFeature(shapes: stations)
        if let casing = map.style?.layer(withIdentifier: "metro-network-casing") as? MLNLineStyleLayer {
            casing.lineColor = NSExpression(forConstantValue: darkMode ? UIColor(liveHex: "#1C1D20") : UIColor.white)
        }
        if let dots = map.style?.layer(withIdentifier: "metro-station-dots") as? MLNCircleStyleLayer {
            dots.circleColor = NSExpression(forConstantValue: darkMode ? UIColor(liveHex: "#2A2C30") : UIColor.white)
        }
        let exits = network.stations.flatMap { station in station.exits.map { exit -> MLNPointFeature in
            let feature = MLNPointFeature(); feature.coordinate = exit.coordinate.locationCoordinate
            feature.attributes = ["stationID": station.id, "icon": exitSign(exit.number)]; return feature
        } }
        metroExitsSource?.shape = MLNShapeCollectionFeature(shapes: exits)
        for id in ["metro-station-names"] {
            if let layer = map.style?.layer(withIdentifier: id) as? MLNSymbolStyleLayer {
                layer.textColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#E6E8EB" : "#33363B"))
                layer.textHaloColor = NSExpression(forConstantValue: darkMode ? UIColor(liveHex: "#1C1D20") : UIColor.white)
            }
        }
        }
        // A bus route or trip in focus pushes the metro back, the way Apple Maps dims other
        // transit; a selected metro line stays fully drawn.
        let focusKey = metroFocusKey
        if focusKey != lastMetroFocusKey, let style = map.style {
            lastMetroFocusKey = focusKey
            let dimmed = focusKey == "dim"
            (style.layer(withIdentifier: "metro-network-lines") as? MLNLineStyleLayer)?.lineOpacity =
                Self.metroLineOpacity(dimmed: dimmed, casing: false)
            (style.layer(withIdentifier: "metro-network-casing") as? MLNLineStyleLayer)?.lineOpacity =
                Self.metroLineOpacity(dimmed: dimmed, casing: true)
            trains?.dimmed = dimmed
            trains?.focusLineIDs = metroFocusLines
            // Stations off the focused lines fade with their lines and lose their names.
            let stationOpacity = NSExpression(mglJSONObject: ["case", ["get", "focus"], dimmed ? 0.45 : 1, 0.3])
            (style.layer(withIdentifier: "metro-station-dots") as? MLNCircleStyleLayer)?.circleOpacity = stationOpacity
            (style.layer(withIdentifier: "metro-station-dots") as? MLNCircleStyleLayer)?.circleStrokeOpacity = stationOpacity
            (style.layer(withIdentifier: "metro-station-names") as? MLNSymbolStyleLayer)?.isVisible = !dimmed
            (style.layer(withIdentifier: "metro-station-names") as? MLNSymbolStyleLayer)?.textOpacity =
                NSExpression(mglJSONObject: ["case", ["get", "focus"], 1, 0])
        }
        trains?.darkAppearance = darkMode; trains?.reduceMotion = reduceMotion
        trains?.selectedID = model.selectedTrainID
        let liveTrains = model.showsLiveTrains
        // While waiting for a metro ride, the train due at the platform is picked out on the map.
        var due: Set<String> = []
        if let index = model.planner.boardingRideIndex, let rides = model.planner.selected?.rides, rides.indices.contains(index),
           rides[index].route.mode != .bus, model.selectedTrainID == nil,
           let next = model.nextTrackedTrain(routeID: rides[index].route.id, direction: rides[index].direction,
               boardingStationID: rides[index].boarding.stationID, alightingStationID: rides[index].alighting.stationID, at: Date()) {
            due = [next.train.id]
        }
        // The trains that run by the timetable are there for everyone: nothing about them is live.
        let ownTrain = model.planner.activeRide.flatMap { model.scheduledTrain(for: $0, at: ScheduleClock.now) }?.id
        trains?.emphasizedIDs = (liveTrains ? due : []).union(model.selectedTrainID == nil ? ownTrain.map { [$0] } ?? [] : [])
        updateScheduledTrains(network: network, focusKey: focusKey, focusLines: focusLines, own: ownTrain)
        let trainKey = "\(network.generatedAt):\(model.metroRevision):\(model.selectedRouteID ?? ""):\(focusKey):\(focusKey == "dim" ? model.selectedTrainID ?? "" : ""):\(liveTrains):\(darkMode)"
        guard trainKey != lastMetroTrainKey else { return }; lastMetroTrainKey = trainKey
        // Trains step back with the rest of the metro while a bus is in focus, and only trains
        // on the focused lines stay while a trip or a train is being followed.
        // Live train positions are a Pro feature (or a free 15-minute look); waits stay free.
        var reports = !liveTrains ? [] : focusKey == "dim" ? model.metroTrains.filter { $0.id == model.selectedTrainID } : model.metroTrains
        if !focusLines.isEmpty {
            reports = reports.filter { report in
                report.id == model.selectedTrainID ||
                    network.pattern(report.patternID, direction: report.direction).map { focusLines.contains($0.lineID) } == true
            }
        }
        if let route = model.selectedRoute, route.mode != .bus {
            let ids = Set(model.metadata.variants(routeID: route.id).map(\.id))
            reports = reports.filter { ids.contains($0.patternID) }
        }
        trains?.ingestTrains(reports, network: network, rail: model.railways.rail)
    }
    private func updateScheduledTrains(network: MetroNetwork, focusKey: String, focusLines: Set<String>, own: String?) {
        let running = model.scheduledTrains, chosen = model.selectedTrainID
        var hasher = Hasher(); for train in running { hasher.combine(train.id); hasher.combine(train.news?.lag.to); hasher.combine(train.news?.lag.since) }
        let key = "\(hasher.finalize()):\(focusKey):\(own ?? ""):\(chosen ?? ""):\(model.selectedRouteID ?? ""):\(network.generatedAt):\(darkMode)"
        guard key != lastScheduleKey else { return }; lastScheduleKey = key
        // As with the live ones: a trip keeps its own train and the lines it rides, a line keeps its trains.
        var lines: Set<String>?
        if focusKey == "dim" { lines = [] } else if !focusLines.isEmpty { lines = focusLines }
        if let route = model.selectedRoute, route.mode.isMetro {
            let ids = Set(model.metadata.variants(routeID: route.id).map(\.id))
            lines = Set(network.patterns.filter { ids.contains($0.id) }.map(\.lineID))
        }
        let shown = running.filter { $0.id == chosen || $0.id == own || lines?.contains($0.train.lineID) ?? true }
        trains?.ingestScheduled(shown, lineColors: Dictionary(network.lines.map { ($0.id, RouteTint.mapHex(for: $0.name, dark: darkMode)) }, uniquingKeysWith: { a, _ in a }))
    }

    func updateTripStops() {
        if let station = model.stationWalk.target {
            let feature = MLNPointFeature(); feature.coordinate = station.coordinate.locationCoordinate
            feature.attributes = ["name": station.bilingualName, "stationID": station.id, "icon": "destination-marker", "waypoint": 0, "minor": 0, "below": 0]
            tripStopsSource?.shape = MLNShapeCollectionFeature(shapes: [feature]); return
        }
        guard let option = model.planner.selected else { tripStopsSource?.shape = nil; return }
        var features: [String: MLNPointFeature] = [:]
        func add(_ coordinate: Coordinate, id: String, title: String, waypoint: Bool = false) {
            let feature = MLNPointFeature(); feature.coordinate = coordinate.locationCoordinate
            feature.attributes = ["name": title, "stationID": id, "icon": waypoint ? "journey-waypoint" : id == "destination" ? "journey-destination" : "journey-boarding", "waypoint": waypoint ? 1 : id == "destination" ? 2 : 0, "minor": 0, "below": 0]; features[id] = feature
        }
        let visibleRides = option.rides.enumerated().filter { _, ride in
            !model.planner.started || model.planner.activeRide?.id == ride.id
        }
        let byTrain = option.rides.contains { $0.train != nil }
        for (index, ride) in visibleRides {
            let route = ride.route.name
            for stop in ride.stops.dropFirst().dropLast() where features[stop.stationID] == nil {
                add(stop.coordinate, id: stop.stationID, title: stop.bilingualName, waypoint: true)
                features[stop.stationID]?.attributes["icon"] = tripIcon("waypoint", route: route)
            }
            add(ride.boarding.coordinate, id: ride.boarding.stationID, title: AppText.text(index == 0 ? "上車" : "轉乘") + " · " + ride.boarding.bilingualName)
            features[ride.boarding.stationID]?.attributes["icon"] = tripIcon("boarding", route: route)
            // Two lines each number their platforms at one station, and the bus stop outside calls it 「捷運…站」; its name is
            // read once, where the next ride is boarded.
            if index > 0, let before = option.rides[index - 1].train == nil && ride.train == nil ? option.rides[index - 1].alighting : nil,
               before.stationID != ride.boarding.stationID, StationSearch.sameStation(before.name, ride.boarding.name),
               before.coordinate.distance(to: ride.boarding.coordinate) < 300 {
                features[before.stationID]?.attributes["name"] = ""
            }
            add(ride.alighting.coordinate, id: ride.alighting.stationID,
                title: AppText.text(index == option.rides.count - 1 ? "下車" : "轉乘") + " · " + ride.alighting.bilingualName)
            features[ride.alighting.stationID]?.attributes["icon"] = tripIcon("alighting", route: route)
            if let run = ride.train {
                features[ride.boarding.stationID]?.attributes["name"] = RailClock.label(run.departure, now: run.departure) + " " + ride.boarding.bilingualName
                features[ride.alighting.stationID]?.attributes["name"] = RailClock.label(run.arrival, now: run.arrival) + " " + ride.alighting.bilingualName
            } else if byTrain {
                for id in [ride.boarding.stationID, ride.alighting.stationID] { features[id]?.attributes["minor"] = 1 }
            }
        }
        // Mark the actual metro entrance where pedestrian directions end, rather
        // than leaving the dots unlabelled short of the underground station centre.
        for (index, leg) in option.walks.enumerated() where !leg.internalTransfer {
            let isVisible = !model.planner.started || model.planner.currentStep == .walk(index)
            guard isVisible else { continue }
            if let access = leg.stationAccess, access.named {
                let id = "entrance:\(index)"
                // The sign alone: the station's own label is right beside it.
                add(access.entering ? leg.to : leg.from, id: id, title: "")
                features[id]?.attributes["icon"] = exitSign(access.exit, entering: access.entering)
                features[id]?.attributes["waypoint"] = 3
            } else if let instruction = leg.stationInstruction {
                let endpoint = option.rides.indices.contains(index) ? leg.to : leg.from
                let id = "entrance:\(index)"
                add(endpoint, id: id, title: instruction)
                features[id]?.attributes["icon"] = "journey-entrance"
                if byTrain { features[id]?.attributes["minor"] = 1 }
            }
            guard let bike = leg.bike else { continue }
            for (station, returning) in [(bike.pickup, false), (bike.dropoff, true)] {
                let now = Date(), dock = model.bikeDock(station.id)
                let supply = BikeSupply.level(dock, at: now, returning: returning)
                let count = dock?.availableCount(returning: returning, at: now)
                let status = count.map { AppText.text(returning ? "可還 %@ 格" : "可借 %@ 輛", $0) }
                    ?? AppText.text(dock?.active == false ? "暫停服務" : returning ? "空位待確認" : "車輛待確認")
                let title = AppText.text(returning ? "還車" : "借車") + " · " + status
                let hex = Self.bikeTint(supply, dark: darkMode)
                let icon = "journey-bike-\(returning ? "return" : "rent")-\(hex)"
                if !tintedTripIcons.contains(icon), let style = map?.style {
                    style.setImage(journeyEndpointIcon(symbol: returning ? "parkingsign" : "bicycle", color: UIColor(liveHex: hex)), forName: icon)
                    tintedTripIcons.insert(icon)
                }
                let id = "bike:\(index):\(returning):\(station.id)"
                add(station.coordinate, id: id, title: title)
                features[id]?.attributes["icon"] = icon
                features[id]?.attributes["bikeStationID"] = station.id
                features[id]?.attributes["returning"] = returning ? 1 : 0
            }
        }
        if let destination = model.planner.destination,
           model.planner.activeRide == nil || (!model.planner.started && (option.rides.last?.alighting.coordinate.distance(to: destination.coordinate) ?? 100) > 35) {
            // A metro station has its name on the map already.
            let named = model.metadata.metro.stations.contains { $0.name == destination.name && $0.coordinate.distance(to: destination.coordinate) < 400 }
            add(destination.coordinate, id: "destination", title: named ? "" : destination.localizedName)
        }
        // 「先去 A 再去 B」: every stop carries its number, the current destination included.
        if !model.planner.started {
            for pin in model.assistantStopPins {
                let icon = "journey-stop-number-\(pin.number)"
                if !tintedTripIcons.contains(icon), let style = map?.style {
                    style.setImage(pinIcon(symbol: "flag.fill", color: UIColor(liveHex: darkMode ? "#FF6961" : "#D93636"), width: 26,
                                           label: "\(pin.number)"), forName: icon)
                    tintedTripIcons.insert(icon)
                }
                if let destination = model.planner.destination, destination.coordinate.distance(to: pin.place.coordinate) < 40 {
                    features["destination"] = nil
                }
                let id = "stop-number-\(pin.number)"
                add(pin.place.coordinate, id: id, title: pin.place.localizedName)
                features[id]?.attributes["icon"] = icon
                features[id]?.attributes["waypoint"] = 2
            }
        }
        // A flag stands up from its place, where the name of the stop next to it would be: that one is written under its stop.
        func near(_ flag: MLNPointFeature, _ stop: MLNPointFeature) -> Bool {
            Coordinate(latitude: flag.coordinate.latitude, longitude: flag.coordinate.longitude)
                .distance(to: Coordinate(latitude: stop.coordinate.latitude, longitude: stop.coordinate.longitude)) < 800
        }
        let flags = features.values.filter { $0.attributes["waypoint"] as? Int == 2 }
        for stop in features.values where stop.attributes["waypoint"] as? Int == 0 && flags.contains(where: { near($0, stop) }) {
            stop.attributes["below"] = 1
        }
        tripStopsSource?.shape = MLNShapeCollectionFeature(shapes: features.keys.sorted().compactMap { features[$0] })
    }

    func updateNearbyStations(force: Bool = false) {
        guard let map, nearbySource != nil else { return }
        guard model.planner.destination == nil, !model.stationWalk.isActive else {
            nearbySource?.shape = nil; lastNearbyCenter = nil; return
        }
        // Hidden station labels need no distance scan, sort, or symbol-layout
        // update while the camera is zooming through the city view.
        guard model.stationBrowsing || map.zoomLevel >= 15.5 else { return }
        let center = Coordinate(latitude: map.centerCoordinate.latitude, longitude: map.centerCoordinate.longitude)
        let time = CACurrentMediaTime()
        if !force, let previous = lastNearbyCenter,
           time - lastNearbyUpdate < 0.5 || previous.distance(to: center) < 20 { return }
        lastNearbyCenter = center; lastNearbyUpdate = time
        let stations: [Station]
        if model.stationBrowsing, !model.query.isEmpty { stations = model.stationMapResults }
        else {
            stations = Array(model.mapSurroundings.stations(within: 1_000, of: center, in: model.metadata).prefix(model.stationBrowsing ? 32 : 18))
        }
        let features = stations.map { station -> MLNPointFeature in
            let feature = MLNPointFeature()
            feature.coordinate = station.coordinate.locationCoordinate
            feature.attributes = ["stationID": station.id, "name": station.id == model.mapLabelStation?.id ? "" : station.localizedName + (station.mode == .bus ? " · " + station.localizedBearing : ""),
                "icon": station.mode == .bus ? "station-marker" : station.mode.isTrain ? "rail-station-marker" : station.mode == .ferry ? "pier-station-marker" : "metro-station-marker"]
            return feature
        }
        nearbySource?.shape = MLNShapeCollectionFeature(shapes: features)
    }

    func updateStationAnchor() {
        guard !model.stationWalk.isActive, let map, let station = model.mapLabelStation else { return }
        let point = map.convert(station.coordinate.locationCoordinate, toPointTo: map)
        let visible = map.bounds.insetBy(dx: -20, dy: -20).contains(point)
        let global = visible ? map.convert(point, to: nil) : nil
        DispatchQueue.main.async { [weak self] in self?.overlay.update(global, zoom: map.zoomLevel) }
    }
}

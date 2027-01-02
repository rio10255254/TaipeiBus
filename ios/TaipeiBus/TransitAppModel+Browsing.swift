import SwiftUI
import Combine
import UIKit
import TransitCore

// Looking around on the map without a journey: stations, lines, vehicles and what is near.
extension TransitAppModel {
    func focusMap(_ target: MapFocus) {
        if case .userLocation = target {} else { stopUserTracking() }
        mapWasMoved = false; focus = target; focusRevision += 1
    }
    func stopUserTracking() { userMapMode = .free }
    func cycleUserTracking() {
        followingTrain = false
        cityFleetMode = false
        let next: UserMapMode = userMapMode == .north ? .heading : .north
        if planner.selected == nil { clearSelection() }
        following = false; walkingMapIndex = nil
        userMapMode = next
        location.request(); focusMap(.userLocation)
        Haptics.selection()
    }
    func beginStationBrowsing() {
        stationBrowsing = true
        let point = [location.usableCoordinate, mapCenter].compactMap { $0 }.first { $0.isInTaiwan } ?? .serviceCenter
        stationBrowseCenter = point
        focusNearbyStations(around: point); sheetDetent = .height(390)
    }
    func focusNearbyStations(around point: Coordinate) {
        let nearby = mapSurroundings.stations(within: 800, of: point, in: metadata)
        focusMap(.journey([point] + nearby.prefix(8).map(\.coordinate)))
    }
    /// The catalog with the timetables of the cities around these points, shown on the map as well once read.
    func withCities(_ base: TransitMetadata, around points: [Coordinate], sources: [TransitSource]? = nil) async -> TransitMetadata {
        if !RegionCatalog.shared.bikes(around: points).isEmpty { await service.wantBikes(around: points); pollBikesInBackground() }
        let value = await service.withCities(base, sources: sources ?? RegionCatalog.shared.timetables(around: points))
        if value.revision != base.revision, metadata.revision == base.revision { metadata = value }
        return value
    }
    func addCitiesInBackground() {
        // A saved stop is wanted wherever the rider is.
        let saved = RegionCatalog.shared.regions.filter { region in
            RegionCatalog.shared.sources(.timetable, in: region).contains { source in favorites.contains { $0.hasPrefix(source.idPrefix) } }
        }.map(\.center)
        var points = [location.usableCoordinate, mapCenter].compactMap { $0 } + saved
#if DEBUG
        points += RegionCatalog.shared.regions.filter { region in
            RegionCatalog.shared.sources(.timetable, in: region).contains { source in ProcessInfo.processInfo.arguments.contains { $0.hasPrefix(source.idPrefix + "-") } }
        }.map(\.center)
#endif
        guard cityTask == nil, !metadata.routes.isEmpty,
              RegionCatalog.shared.timetables(around: points).contains(where: { !metadata.cities.contains($0.id) }) else { return }
        cityTask = Task { [weak self] in
            guard let self else { return }
            _ = await withCities(metadata, around: points)
            cityTask = nil
        }
    }
    func mapCenterChanged(_ point: Coordinate) {
        mapCenter = point
        addCitiesInBackground()
        let catalog = RegionCatalog.shared
        // Taoyuan and Keelung are planned with Taipei, but only the buses that come from there report where they are.
        let buses = catalog.region(at: point).map { !catalog.sources(.bus, in: $0).isEmpty } ?? false &&
            (catalog.timetables(around: [point]).isEmpty || snapshot.vehicles.contains { $0.coordinate.distance(to: point) < 3_000 })
        if buses != mapShowsBuses { mapShowsBuses = buses }
        if stationBrowsing, stationBrowseCenter.map({ $0.distance(to: point) > 30 }) ?? true { stationBrowseCenter = point }
    }
    func browseNearMe() {
        location.request()
        if let point = location.displayCoordinate, point.isInTaiwan {
            query = ""; stationBrowseCenter = point; focusNearbyStations(around: point)
        }
        sheetDetent = .height(390)
    }
    func returnToBrowse() {
        clearSelection(); query = browseQuery
        stationBrowsing = mode == .stops
        sheetDetent = mode == .stops ? .height(390) : .large
    }
    func showWalkOnMap(_ index: Int) {
        guard let option = planner.selected, option.walks.indices.contains(index) else { return }
        let walk = option.walks[index]
        walkingMapIndex = index
        following = false
        updateWalkingLocation()
        let points = planner.walkingCoordinates(at: index)
        focusMap(.journey(points.isEmpty ? [walk.from, walk.to] : points))
    }
    func selectStation(_ station: Station) {
        selectedTrainID = nil; followingTrain = false
        routeOverviewReturn = nil; routeOriginStationID = nil
        if selectedStationID == nil { browseQuery = query }
        stationBrowsing = false
        recentStationIDs = [station.id] + Array(recentStationIDs.filter { $0 != station.id }.prefix(7))
        defaults.set(recentStationIDs, forKey: "recentStations")
        selectedStationID = station.id
        selectedRouteID = nil; routeBoardingStopID = nil; allRouteVariants = true; selectedVehicleID = nil; following = false; query = ""
        focusMap(.station(station.id)); sheetDetent = .height(330)
        selectionRevision += 1
        Haptics.selection()
    }
    func selectRoute(_ route: BusRoute, direction: String = "0", variantOnly: Bool = false, boardingStopID: String? = nil) {
        selectedTrainID = nil; followingTrain = false
        if let station = selectedStationID { routeOriginStationID = station }
        else if selectedRoute?.parentID != route.parentID { routeOriginStationID = nil }
        let context = boardingStopID ?? selectedStation?.stopIDs.first {
            metadata.stops[$0].map { $0.routeID == route.parentID && $0.direction == direction } == true
        } ?? (selectedRoute?.parentID == route.parentID ? routeBoardingStopID : nil)
        recentRouteIDs = [route.parentID] + Array(recentRouteIDs.filter { $0 != route.parentID }.prefix(7))
        defaults.set(recentRouteIDs, forKey: "recentRoutes")
        if selectedRouteID == nil { browseQuery = query }
        stationBrowsing = false
        selectedRouteID = route.id; allRouteVariants = !variantOnly
        let available = metadata.directions(routeID: route.id, allVariants: !variantOnly)
        self.direction = available.contains(direction) ? direction : available.first ?? "0"
        routeBoardingStopID = context
        if let previous = context.flatMap({ metadata.stops[$0] }), previous.direction != self.direction {
            routeBoardingStopID = routeStops.first { $0.name == previous.name && $0.coordinate.distance(to: previous.coordinate) < 250 }?.id
        }
        // Opened from route search: start at the rider's nearest stop on this direction, as a stop
        // board would, instead of asking them to find it in a list of every stop on the route.
        if routeBoardingStopID == nil, let here = location.usableCoordinate,
           let nearest = routeStops.min(by: { $0.coordinate.distance(to: here) < $1.coordinate.distance(to: here) }),
           nearest.coordinate.distance(to: here) <= 600 {
            routeBoardingStopID = nearest.id
        }
        selectedStationID = nil; selectedVehicleID = nil; following = false; query = ""
        focusMap(.route(route.id)); sheetDetent = .height(520)
        selectionRevision += 1
        Haptics.selection()
    }
    func selectVehicle(_ vehicle: BusVehicle) {
        if selectedVehicleID == nil, let routeID = selectedRouteID {
            routeOverviewReturn = (routeID, direction, allRouteVariants, routeBoardingStopID)
        }
        selectedVehicleID = vehicle.id; selectedRouteID = vehicle.routeID; allRouteVariants = false
        // Looking at a bus is free; the follow camera starts only with Pro (or an explicit trial).
        selectedStationID = nil; direction = vehicle.direction; following = hasProAccess; query = ""
        focusMap(.vehicle(vehicle.id)); sheetDetent = .height(330)
        selectionRevision += 1
        Haptics.selection()
    }
    func toggleCityFleet() {
#if DEBUG
        TouchLog.action("city")
#endif
        if cityFleetMode {
            cityFleetMode = false; clearSelection(); focusMap(.leaveCity)
        } else {
            clearSelection(); stationBrowsing = false; cityFleetMode = true
            focusMap(.cityOverview)
        }
        Haptics.selection()
    }
    func leaveCityForJourney() { cityFleetMode = false }
    var cityVehicles: [BusVehicle] {
        let now = Date()
        return snapshot.vehicles.filter { $0.hasReliablePosition(at: now) }
    }
    func changeRouteVariant(_ variant: BusRoute?) {
        guard let selected = selectedRoute else { return }
        let route = variant ?? metadata.parents[selected.parentID] ?? selected
        selectedRouteID = route.id; allRouteVariants = variant == nil
        let available = metadata.directions(routeID: route.id, allVariants: allRouteVariants)
        if !available.contains(direction) { direction = available.first ?? "0" }
        selectedVehicleID = nil; following = false
        focusMap(.route(route.id))
        Haptics.selection()
    }
    func clearSelection() {
        selectedTrainID = nil; followingTrain = false
        routeOverviewReturn = nil; routeOriginStationID = nil
#if DEBUG
        debugActions.append("clear-selection")
#endif
        let returningToCity = cityFleetMode && (selectedVehicleID != nil || selectedRouteID != nil || selectedStationID != nil)
        selectedVehicleID = nil; selectedRouteID = nil; routeBoardingStopID = nil; allRouteVariants = true; selectedStationID = nil; following = false
        sheetDetent = .height(330)
        if returningToCity { focusMap(.returnToCity) }
    }
    func toggleFavorite(_ station: Station) {
        if favorites.contains(station.id) { favorites.remove(station.id) } else { favorites.insert(station.id) }
        defaults.set(Array(favorites), forKey: "favoriteStations")
        Haptics.toggle(favorites.contains(station.id))
    }

    func stations(query: String) -> [Station] {
        let position = location.usableCoordinate?.isInTaiwan == true ? location.usableCoordinate! : .serviceCenter
        return metadata.stationSearch.search(query, near: position, favorites: favorites, recent: recentStationIDs, vocabulary: vocabulary)
    }
    var stationSearchContextKey: String {
        "\(metadata.revision):\(liveSettings.revision):\(location.revision):\(favorites.sorted()):\(recentStationIDs):\(stationBrowsing):\(stationBrowseCenter?.latitude ?? 0):\(stationBrowseCenter?.longitude ?? 0)"
    }
    func findStations(query: String, limit: Int = 40) async -> [Station] {
        let userPoint = location.displayCoordinate.flatMap { $0.isInTaiwan ? $0 : nil } ?? .serviceCenter
        let point = stationBrowsing ? stationBrowseCenter ?? userPoint : userPoint
        let results = await stationLookup.search(metadata: metadata, query: query, near: point, favorites: favorites,
            recent: recentStationIDs, limit: limit, settingsRevision: liveSettings.revision, vocabulary: vocabulary)
        if stationBrowsing, query.isEmpty {
            return results.filter { favorites.contains($0.id) || recentStationIDs.contains($0.id) || $0.coordinate.distance(to: point) <= 1_000 }
        }
        return results
    }

    func arrivalEstimate(_ approach: VehicleApproach, ride: TransitRide, at date: Date) -> VehicleArrivalEstimate {
        arrivalForecast.estimate(approach, ride: ride, metadata: metadata, at: date)
    }

    func arrivalPrediction(_ vehicle: BusVehicle, stopID: String, at date: Date, onboard: Bool = false) -> VehicleArrivalPrediction? {
        arrivalForecast.prediction(vehicle, stopID: stopID, metadata: metadata, at: date, allowTypicalWhenStopped: onboard)
    }

    func arrivalDisplay(_ vehicle: BusVehicle, stopID: String, at date: Date, onboard: Bool = false) -> VehicleArrivalDisplay {
        let official = onboard ? nil : snapshot.estimates.value(routeID: vehicle.parentRouteID, stopID: stopID, at: date)
        return arrivalForecast.display(vehicle, stopID: stopID, metadata: metadata, at: date,
            officialSeconds: official, allowTypicalWhenStopped: onboard)
    }

    /// Under the official minutes of a stop, the bus they are about says the same: 「7 分」 stood over 「約 9 分」 for one
    /// and the same bus.
    func approachLabel(_ display: VehicleArrivalDisplay, routeID: String, stopID: String, at date: Date) -> String {
        guard display.isOfficialNext, let official = snapshot.estimates.value(routeID: routeID, stopID: stopID, at: date), official >= 0 else { return display.label }
        return BoardingWait.officialLabel(Double(official), at: date)
    }
    func approachLabel(_ vehicle: BusVehicle, to ride: TransitRide, at date: Date) -> String {
        approachLabel(arrivalDisplay(vehicle, stopID: ride.boarding.id, at: date), routeID: ride.route.parentID, stopID: ride.boarding.id, at: date)
    }
    func plannedRideTime(_ ride: TransitRide, at date: Date) -> RidingTimeEstimate {
        if !planner.started, let option = planner.selected, let index = option.rides.firstIndex(where: { $0.id == ride.id }) {
            let values = planner.ridingEstimates(option, at: date)
            if values.indices.contains(index) { return values[index] }
        }
        // Under way, the steps and the arrival clock tell of the same ride.
        if planner.started, let known = rideTimesAhead[ride.id] { return known }
        return arrivalForecast.ridingEstimate(ride, metadata: metadata, at: date, estimates: snapshot.estimates)
    }
}

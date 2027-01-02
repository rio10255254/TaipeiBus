import SwiftUI
import MapLibre
import CoreLocation
import MetalKit
import TransitCore

// What a finger on the map means: a bus, a train, a dock, a stop or a place.
extension NativeBusMap.Coordinator {
    @objc func selectBus(_ gesture: UITapGestureRecognizer) {
        guard let map, let buses else { return }
        let point = gesture.location(in: map)
#if DEBUG
        model.recordMapTap("map-tap:\(Int(point.x)),\(Int(point.y))")
#endif
        // The journey's own borrow/return pins are explicit actions. Resolve
        // them before nearby transit symbols that share the same entrance.
        if let bike = plannedBikeStation(at: point, map: map) {
            model.selectBikeStation(bike.id, returning: bike.returning)
            return
        }
        let rect = CGRect(x: point.x - 22, y: point.y - 22, width: 44, height: 44)
        let features = map.visibleFeatures(in: rect, styleLayerIdentifiers: Set(["nearby-station-dots", "nearby-station-names", "journey-stop-dots", "journey-destination-flag", "journey-local-dots", "journey-waypoint-dots", "journey-stop-names", "journey-flagged-names", "journey-local-names", "metro-station-dots", "metro-station-names", "metro-exit-labels", "rail-station-dots-major", "rail-station-dots-minor", "rail-station-names-major", "rail-station-names-minor"]))
        let station = features.compactMap { feature -> Station? in
            guard let id = feature.attribute(forKey: "stationID") as? String else { return nil }
            return model.metadata.stations[id]
        }.min { a, b in
            let x = map.convert(a.coordinate.locationCoordinate, toPointTo: map)
            let y = map.convert(b.coordinate.locationCoordinate, toPointTo: map)
            return hypot(x.x - point.x, x.y - point.y) < hypot(y.x - point.x, y.y - point.y)
        }
        // Buses run above the metro lines, so both can be under the finger: the nearer one is the one meant.
        let nearestBus = buses.hitTest(point)
        if let train = trains?.hitTest(point), train.distance <= nearestBus?.distance ?? .infinity {
            if model.scheduledTrain(train.id) != nil {
                // The card first; the camera follows on request.
                if model.selectedStationID != nil, model.planner.selected == nil { model.mapDismissRevision += 1 }
                model.tappedPlace = nil; model.followingTrain = false; model.selectedTrainID = train.id; Haptics.selection(); return
            }
            model.selectedTrainID = train.id; model.metroRevisionForSelection(); return
        }
        if model.stationBrowsing, let station { model.selectStation(station); return }
        guard let id = nearestBus?.id, let bus = model.snapshot.vehicles.first(where: { $0.id == id }) else {
#if DEBUG
            model.recordMapTap("map-tap:no-bus")
#endif
            // A YouBike dock often stands beside a stop: whichever is nearer the finger is the one meant.
            let bike = nearestBikeStation(at: point, map: map)
            var bikeCloser = false
            if let bike, let dock = model.bikeNetwork.station(bike) {
                if let station {
                    let dockPoint = map.convert(dock.coordinate.locationCoordinate, toPointTo: map)
                    let stopPoint = map.convert(station.coordinate.locationCoordinate, toPointTo: map)
                    bikeCloser = hypot(dockPoint.x - point.x, dockPoint.y - point.y) < hypot(stopPoint.x - point.x, stopPoint.y - point.y)
                } else { bikeCloser = true }
            }
            if let bike, bikeCloser { model.selectBikeStation(bike); revealAboveCard(point, map: map) }
            else if let station { model.tappedPlace = nil; model.selectStation(station) }
            else if model.selectedBikeStationID != nil { model.selectedBikeStationID = nil }
            else { selectPlace(at: point, map: map) }
            return
        }
        // A stop directly under the finger wins over a bus that merely stands beside it.
        if let station {
            let stopPoint = map.convert(station.coordinate.locationCoordinate, toPointTo: map)
            let busPosition = buses.pose(id: id, time: CACurrentMediaTime(), now: Date())?.coordinate ?? bus.coordinate
            let busPoint = map.convert(busPosition.locationCoordinate, toPointTo: map)
            if hypot(stopPoint.x - point.x, stopPoint.y - point.y) < hypot(busPoint.x - point.x, busPoint.y - point.y) {
                model.tappedPlace = nil; model.selectStation(station); return
            }
        }
        // Only rendered 3D buildings can occlude a bus. Cached building
        // footprints must not block taps in the flat, zoomed-out city view.
        let buildings = map.style?.layer(withIdentifier: "building-3d")
        let buildingsVisible = buildings?.isVisible == true && buildingOpacity > 0.02 &&
            map.zoomLevel >= Double(buildings?.minimumZoomLevel ?? 15) &&
            map.zoomLevel < Double(buildings?.maximumZoomLevel ?? 24)
        let occluded = buildingsVisible && !(model.highlightVehicle && model.selectedVehicleID == id) &&
            !map.visibleFeatures(at: point, styleLayerIdentifiers: Set(["building-3d"])).isEmpty
#if DEBUG
        model.recordMapTap("map-hit:\(bus.plate):occluded=\(occluded)")
#endif
        if occluded { return }
        model.selectVehicle(bus)
    }
    /// A dock is a small dot: a tap within the same finger-sized box takes the nearest one,
    /// and only when no bus stop, train or bus is under the finger.
    private func nearestBikeStation(at point: CGPoint, map: MLNMapView) -> String? {
        guard model.showsBikeStations else { return nil }
        let rect = CGRect(x: point.x - 22, y: point.y - 22, width: 44, height: 44)
        let features = map.visibleFeatures(in: rect, styleLayerIdentifiers: Set(["bike-station-dots", "bike-station-counts"]))
        return features.compactMap { feature -> (String, CGFloat)? in
            guard let id = feature.attribute(forKey: "bikeStationID") as? String,
                  let station = model.bikeNetwork.station(id) else { return nil }
            let position = map.convert(station.coordinate.locationCoordinate, toPointTo: map)
            return (id, hypot(position.x - point.x, position.y - point.y))
        }.min { $0.1 < $1.1 }?.0
    }

    private func plannedBikeStation(at point: CGPoint, map: MLNMapView) -> (id: String, returning: Bool)? {
        guard model.planner.selected?.cycles == true else { return nil }
        let rect = CGRect(x: point.x - 22, y: point.y - 22, width: 44, height: 44)
        return map.visibleFeatures(in: rect, styleLayerIdentifiers: Set(["journey-stop-dots", "journey-stop-names", "journey-flagged-names"]))
            .compactMap { feature -> (id: String, returning: Bool, distance: CGFloat)? in
                guard let id = feature.attribute(forKey: "bikeStationID") as? String,
                      let station = model.bikeNetwork.station(id) else { return nil }
                let projected = map.convert(station.coordinate.locationCoordinate, toPointTo: map)
                return (id, (feature.attribute(forKey: "returning") as? NSNumber)?.boolValue ?? false,
                        hypot(projected.x - point.x, projected.y - point.y))
            }.min { $0.distance < $1.distance }.map { ($0.id, $0.returning) }
    }

    /// Places are only offered while the map is free to browse, never over a trip or a
    /// selected stop, route or bus. A tap on empty map clears the current place.
    private func selectPlace(at point: CGPoint, map: MLNMapView) {
        // Tapping away from a timetable train closes its card.
        if model.releaseScheduledTrain() { return }
        let browsing = model.selectedStationID == nil && model.selectedRouteID == nil &&
            model.selectedVehicleID == nil && model.planner.selected == nil && !model.cityFleetMode
        // A station is a light selection, like a place or a YouBike dock: tapping empty map lets go of it.
        // A route, a bus or a trip stays, so a stray tap never loses what the rider is following.
        if model.selectedStationID != nil, model.selectedRouteID == nil, model.selectedVehicleID == nil,
           model.selectedTrainID == nil, model.planner.selected == nil, !model.stationWalk.isActive, !model.cityFleetMode {
            model.mapDismissRevision += 1
            return
        }
        guard browsing else { return }
        let rect = CGRect(x: point.x - 24, y: point.y - 24, width: 48, height: 48)
        let features = map.visibleFeatures(in: rect, styleLayerIdentifiers: Self.placeLayerIDs)
        let nearest = features.compactMap { $0 as? MLNPointFeature }.min { a, b in
            let x = map.convert(a.coordinate, toPointTo: map), y = map.convert(b.coordinate, toPointTo: map)
            return hypot(x.x - point.x, x.y - point.y) < hypot(y.x - point.x, y.y - point.y)
        }
        guard let feature = nearest, let kind = feature.attribute(forKey: "class") as? String,
              let name = (feature.attribute(forKey: "name:zh") ?? feature.attribute(forKey: "name")) as? String else {
            if model.tappedPlace != nil { model.tappedPlace = nil }
            return
        }
        let english = (feature.attribute(forKey: "name:en") ?? feature.attribute(forKey: "name_en")) as? String
        let place = MapPlaceSelection(name: name, englishName: english, kind: kind,
            coordinate: Coordinate(latitude: feature.coordinate.latitude, longitude: feature.coordinate.longitude))
        model.tappedPlace = model.tappedPlace == place ? nil : place
        Haptics.selection()
        if model.tappedPlace != nil { revealAboveCard(point, map: map) }
    }

    /// The card for a tapped place or dock rises over the bottom of the map. A pin tapped down there
    /// glides up clear of it, so the card never covers the thing it describes.
    private func revealAboveCard(_ point: CGPoint, map: MLNMapView) {
        let limit = map.bounds.maxY - map.contentInset.bottom - 84
        guard point.y > limit, !model.following, model.userMapMode == .free else { return }
        let centre = map.convert(map.centerCoordinate, toPointTo: map)
        let camera = savedCamera(map.camera)
        camera.centerCoordinate = map.convert(CGPoint(x: centre.x, y: centre.y + point.y - limit), toCoordinateFrom: map)
        moveCamera(camera, map: map, duration: 0.35)
    }
    static let placeLayerIDs: Set<String> = ["poi", "poi_dense", "poi_dense_street", "poi_landmark"]
    static func placeCategory(_ kind: String) -> (name: String, symbol: String, hex: String, darkHex: String, classes: [String])? {
        poiCategories.first { $0.classes.contains(kind) }
    }
    func updateTappedPlace(_ style: MLNStyle) {
        guard lastTappedPlace != model.tappedPlace || lastTappedDark != darkMode ||
              style.source(withIdentifier: "tapped-place") == nil else { return }
        lastTappedPlace = model.tappedPlace; lastTappedDark = darkMode
        let source = (style.source(withIdentifier: "tapped-place") as? MLNShapeSource) ?? {
            let source = MLNShapeSource(identifier: "tapped-place", shape: nil, options: nil)
            style.addSource(source)
            let layer = MLNSymbolStyleLayer(identifier: "tapped-place-pin", source: source)
            layer.iconImageName = NSExpression(forKeyPath: "icon")
            // pinIcon draws the tip at the image center, so the default center anchor lands it on the place.
            layer.iconAllowsOverlap = NSExpression(forConstantValue: true)
            layer.iconIgnoresPlacement = NSExpression(forConstantValue: true)
            style.addLayer(layer)
            return source
        }()
        guard let place = model.tappedPlace else { source.shape = nil; return }
        let category = Self.placeCategory(place.kind)
        let icon = "tapped-place-" + (category?.name ?? "poi") + (darkMode ? "-dark" : "")
        if style.image(forName: icon) == nil {
            style.setImage(pinIcon(symbol: category?.symbol ?? "mappin",
                                   color: UIColor(liveHex: darkMode ? category?.darkHex ?? "#A7B3C6" : category?.hex ?? "#6E7C91")), forName: icon)
        }
        let feature = MLNPointFeature(); feature.coordinate = place.coordinate.locationCoordinate
        feature.attributes = ["icon": icon]
        source.shape = feature
    }
}

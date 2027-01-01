import SwiftUI
import MapLibre
import CoreLocation
import MetalKit
import TransitCore

// What the native tests and the speed checks read from the map; none of this is in a released app.
extension NativeBusMap.Coordinator {
#if DEBUG
    func setZoomProbeMode(_ mode: String) {
        guard let map, let style = map.style else { return }
        if mode == "begin" { zoomProbe.begin(mode: zoomProbeMode); return }
        if mode == "end" { zoomProbe.end(); return }
        zoomProbe.end()
        if mode == "flat-view" || mode == "3d-view" {
            let camera = savedCamera(map.camera)
            camera.pitch = mode == "3d-view" ? 57 : 0
            camera.altitude = MLNAltitudeForZoomLevel(18, camera.pitch, camera.centerCoordinate.latitude, map.bounds.size)
            zoomProbeCamera = savedCamera(camera); map.setCamera(camera, animated: false)
            return
        }
        if zoomProbeCamera == nil { zoomProbeCamera = savedCamera(map.camera) }
        let desiredStyle = mode == "legacy-poi" ? "legacy" : "bounded"
        if desiredStyle != zoomProbeStyle {
            guard let url = Bundle.main.url(forResource: "taipei", withExtension: "json"),
                  let bytes = try? Data(contentsOf: url),
                  var document = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  var layers = document["layers"] as? [[String: Any]],
                  var sources = document["sources"] as? [String: Any] else { return }
            if desiredStyle == "legacy" {
                sources.removeValue(forKey: "viewport-places")
                for i in layers.indices where (layers[i]["id"] as? String ?? "").hasPrefix("poi") {
                    layers[i]["source"] = "openmaptiles"; layers[i]["source-layer"] = "poi"
                    layers[i]["filter"] = ViewportPlaceRenderer.legacyFilter(layers[i]["id"] as? String ?? "")
                }
            }
            document["layers"] = layers; document["sources"] = sources
            guard let encoded = try? JSONSerialization.data(withJSONObject: document) else { return }
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("zoom-\(desiredStyle).json")
            guard (try? encoded.write(to: path, options: .atomic)) != nil else { return }
            places.stop(); zoomProbeStyle = desiredStyle; zoomProbeMode = mode
            zoomProbeStyleReady = false; zoomProbeFullyRendered = false
            zoomProbeVisibility.removeAll(); lastTestCameraAt = 0
            map.styleURL = path
            return
        }
        if zoomProbeVisibility.isEmpty {
            zoomProbeVisibility = Dictionary(uniqueKeysWithValues: style.layers.map { ($0.identifier, $0.isVisible) })
        }
        zoomProbeMode = mode
        for layer in style.layers {
            var visible = zoomProbeVisibility[layer.identifier] ?? layer.isVisible
            if mode == "no-poi", layer.identifier.hasPrefix("poi") { visible = false }
            if mode == "no-text", layer is MLNSymbolStyleLayer { visible = false }
            if mode == "no-3d", layer is MLNFillExtrusionStyleLayer { visible = false }
            if mode == "no-bus", layer === buses { visible = false }
            if mode == "old-labels", layer.identifier == "poi_dense_street" { visible = false }
            layer.isVisible = visible
        }
        if let camera = zoomProbeCamera { map.setCamera(savedCamera(camera), animated: false) }
        lastTestCameraAt = 0
    }

    func recordTestCamera(_ mapView: MLNMapView) {
        if ProcessInfo.processInfo.arguments.contains("--test-map-controls"), mapView.style != nil,
           CACurrentMediaTime() - lastTestCameraAt >= 0.5 {
            lastTestCameraAt = CACurrentMediaTime()
            let center = Coordinate(latitude: mapView.centerCoordinate.latitude, longitude: mapView.centerCoordinate.longitude)
            var state: [String: Any] = ["latitude": center.latitude, "longitude": center.longitude, "zoom": mapView.zoomLevel,
                "heading": mapView.direction, "pitch": mapView.camera.pitch, "mode": model.userMapMode.rawValue,
                "station": model.selectedStationID ?? "", "stationDistance": model.selectedStation.map { center.distance(to: $0.coordinate) } ?? -1,
                "queryMarkers": model.stationMapResults.count, "browsing": model.stationBrowsing, "mapWasMoved": model.mapWasMoved,
                "userMarkerVisible": !locationMarker.isHidden, "userHeadingVisible": locationMarker.headingVisible,
                "userMarkerX": locationMarker.center.x, "userMarkerY": locationMarker.center.y,
                "userFanAngle": locationMarker.directionAngle,
                "stationSymbol": mapView.style?.layer(withIdentifier: "nearby-station-dots") is MLNSymbolStyleLayer]
            state["cityMode"] = model.cityFleetMode
            state["selectedVehicle"] = model.selectedVehicleID ?? ""
            state["following"] = model.following
            state["cameraMoving"] = cameraMoving || pendingInset != nil
            state["fullyRendered"] = zoomProbeFullyRendered
            state["language"] = model.language.rawValue
            state["selectedJourney"] = model.planner.selectedID ?? ""
            state["userFixAge"] = model.location.updatedAt.map { Date().timeIntervalSince($0) } ?? -1
            state["userFixAccuracy"] = model.location.accuracy ?? -1
            state["nearbyStationsVisible"] = mapView.style?.layer(withIdentifier:"nearby-station-dots")?.isVisible ?? false
            state["waypointOverlapAllowed"] = (mapView.style?.layer(withIdentifier:"journey-waypoint-dots") as? MLNSymbolStyleLayer)?.iconAllowsOverlap?.constantValue as? Bool ?? true
            let open = mapView.bounds.inset(by: mapView.contentInset)
            state["routeViewport"] = ["x":open.minX,"y":open.minY,"width":open.width,"height":open.height]
            if model.planner.selected != nil, !model.planner.started {
                let points = model.planner.mapCoordinates.map { mapView.convert($0.locationCoordinate, toPointTo: mapView) }
                if !points.isEmpty {
                    let xs = points.map(\.x), ys = points.map(\.y)
                    let bounds = CGRect(x:xs.min()!,y:ys.min()!,width:xs.max()!-xs.min()!,height:ys.max()!-ys.min()!)
                    state["routeFraming"] = ["minX":bounds.minX,"maxX":bounds.maxX,"minY":bounds.minY,"maxY":bounds.maxY,
                        "widthUsage":bounds.width/max(1,open.width),"heightUsage":bounds.height/max(1,open.height),
                        "inside":open.insetBy(dx:-2,dy:-2).contains(bounds)] as [String:Any]
                }
            }
            state["actions"] = Array(model.debugActions.suffix(12))
            if ProcessInfo.processInfo.arguments.contains("--test-transitions") {
                state["reduceMotion"] = reduceMotion
                state["transitions"] = cameraTransitions.map { trace in
                    ["duration": trace.duration, "targetZoom": trace.targetZoom, "samples": trace.samples] as [String: Any]
                }
            }
            state["darkMode"] = darkMode
            state["themeBackground"] = darkMode ? "#1C1D20" : "light"
            state["pid"] = ProcessInfo.processInfo.processIdentifier
            state["fleetInput"] = buses?.inputVehicleCount ?? 0
            state["placeLabels"] = places.diagnostics
            state["fleetSampled"] = buses?.sampledVehicleCount ?? 0
            state["routeFleetEmphasized"] = buses?.emphasizedIDs.count ?? 0
            state["routeBoardingStop"] = model.routeBoardingStopID ?? ""
            state["routeBoardingStation"] = model.routeBoardingStop?.stationID ?? ""
            state["stationLabelCompact"] = overlay.compactStation
            state["stationWalkActive"] = model.stationWalk.isActive
            state["stationWalkPoints"] = model.stationWalk.coordinates.count
            state["stationWalkTarget"] = model.stationWalk.target?.id ?? ""
            state["autoVisibilityAdjustments"] = visibilityAdjustments
            state["walkingActive"] = model.activeWalkingIndex != nil
            state["walkingAccuracyConfigured"] = model.location.walkingAccuracyConfigured
            state["walkingConfirmed"] = model.planner.walkingProgress?.locationConfirmed ?? false
            state["walkingRemainingMeters"] = model.planner.walkingProgress?.remainingDistance ?? -1
            state["walkingRecalculating"] = model.planner.walkingRecalculating
            state["walkingLineColor"] = darkMode ? MapChrome.walkingDark : MapChrome.walkingLight
            state["walkingPointCount"] = model.activeWalkingIndex.map { model.planner.walkingCoordinates(at: $0).count } ?? 0
            let layerIDs = mapView.style?.layers.map(\.identifier) ?? []
            state["walkingAboveBuildings"] = (layerIDs.firstIndex(of: "journey-walking-line") ?? 0) > (layerIDs.firstIndex(of: "building-3d") ?? 0)
            state["selectedBikeStation"] = model.selectedBikeStationID ?? ""
            state["selectedBikeReturning"] = model.selectedBikeStationReturning
            var seenBikePins = Set<String>()
            state["exitSignsShown"] = mapView.visibleFeatures(in: mapView.bounds, styleLayerIdentifiers: Set(["journey-entrance-signs"])).count
            state["flagsShown"] = mapView.visibleFeatures(in: mapView.bounds, styleLayerIdentifiers: Set(["journey-destination-flag"])).count
            state["flagsAboveTracks"] = (layerIDs.firstIndex(of: "journey-destination-flag") ?? 0) > (layerIDs.firstIndex(of: "native-metro-trains") ?? 0)
            state["visibleBikePins"] = mapView.visibleFeatures(in: mapView.bounds, styleLayerIdentifiers: Set(["bike-station-dots", "bike-station-counts"]))
                .compactMap { feature -> [String: Any]? in
                    guard let id = feature.attribute(forKey: "bikeStationID") as? String,
                          seenBikePins.insert(id).inserted,
                          let station = model.bikeNetwork.station(id),
                          model.bikeDock(id)?.isFresh(at: Date()) == true else { return nil }
                    let point = mapView.convert(station.coordinate.locationCoordinate, toPointTo: mapView)
                    return ["id": id, "x": point.x, "y": point.y]
                }
            state["plannedBikePins"] = (model.planner.selected?.walks.compactMap(\.bike) ?? []).flatMap { bike -> [[String: Any]] in
                [(bike.pickup, false), (bike.dropoff, true)].map { station, returning in
                    let point = mapView.convert(station.coordinate.locationCoordinate, toPointTo: mapView)
                    return ["id": station.id, "returning": returning, "x": point.x, "y": point.y]
                }
            }
            state["fleetVisible"] = buses?.renderedVehicleCount ?? 0
            state["fleetModels"] = buses?.modelVehicleCount ?? 0
            state["metroLines"] = model.railways.metro.lines.count
            state["metroStations"] = model.metadata.metro.stations.count
            state["trainModels"] = trains?.modelVehicleCount ?? 0
            state["selectedTrain"] = model.selectedTrainID ?? ""
            state["scheduledTrains"] = model.scheduledTrains.count
            state["scheduleSeconds"] = model.scheduleSeconds
            state["scheduledRail"] = model.scheduledTrains.filter { $0.train.kind != nil }.count
            state["followingTrain"] = model.followingTrain
            state["labelHides"] = overlay.hides
            if let point = trains?.testVisiblePoint(in: mapView.bounds.inset(by: mapView.contentInset).insetBy(dx: 48, dy: 60)) {
                state["trainHitID"] = point.id; state["trainHitX"] = point.point.x; state["trainHitY"] = point.point.y
            }
            state["trainEncodeMs"] = trains?.lastEncodeMilliseconds ?? 0
            state["fleetCompactModels"] = buses?.compactVehicleCount ?? 0
            state["fleetDetailedModels"] = buses?.detailedVehicleCount ?? 0
            state["fleetEncodeMs"] = buses?.lastEncodeMilliseconds ?? 0
            state["fleetDenseFrames"] = buses?.denseFrameCount ?? 0
            state["fleetEncodeP95Ms"] = buses?.denseEncodeP95 ?? 0
            state["fleetFrameMedianMs"] = buses?.denseFrameMedian ?? 0
            state["fleetFrameP95Ms"] = buses?.denseFrameP95 ?? 0
            if let pose = buses?.testMotionPose() {
                state["fleetProbeID"] = pose.id; state["fleetProbeLongitude"] = pose.coordinate.longitude
                state["fleetProbeObservedAt"] = pose.observedAt.timeIntervalSince1970
                state["fleetProbeFrameTime"] = CACurrentMediaTime()
            }
            if let observation = buses?.testMotionObservation() {
                state["fleetProbeSourceLongitude"] = observation.coordinate.longitude
                state["fleetProbeSourceObservedAt"] = observation.observedAt.timeIntervalSince1970
            }
            state["gpsSourceUpdatedAt"] = model.snapshot.sourceUpdatedAt?.timeIntervalSince1970 ?? 0
            state["vehicleRefreshSeconds"] = model.refreshSeconds
            state["vehicle"] = model.selectedVehicleID ?? ""
            if let point = buses?.testVisiblePoint(in: mapView.bounds.inset(by: mapView.contentInset).insetBy(dx: 32, dy: 32)) {
                state["busHitID"] = point.id; state["busHitX"] = point.point.x; state["busHitY"] = point.point.y
            }
            if model.tappedPlace == nil, model.selectedStationID == nil, model.planner.selected == nil {
                // A rendered place well inside the open map, for the tap-to-route check.
                let open = mapView.bounds.inset(by: mapView.contentInset).insetBy(dx: 60, dy: 60)
                if let place = mapView.visibleFeatures(in: open, styleLayerIdentifiers: Self.placeLayerIDs)
                    .compactMap({ $0 as? MLNPointFeature }).first {
                    let pixel = mapView.convert(place.coordinate, toPointTo: mapView)
                    state["placeX"] = pixel.x; state["placeY"] = pixel.y
                }
            }
            state["tappedPlace"] = model.tappedPlace?.name ?? ""
            if model.stationBrowsing {
                let visible = mapView.bounds.inset(by: mapView.contentInset).insetBy(dx: 24, dy: 24)
                let markers = mapView.visibleFeatures(in: visible, styleLayerIdentifiers: Set(["nearby-station-dots"]))
                if let id = markers.first?.attribute(forKey: "stationID") as? String, let station = model.metadata.stations[id] {
                    let pixel = mapView.convert(station.coordinate.locationCoordinate, toPointTo: mapView)
                    state["markerX"] = pixel.x; state["markerY"] = pixel.y; state["markerID"] = id
                }
            }
            if ProcessInfo.processInfo.arguments.contains("--test-zoom-performance") {
                state["zoomPerformance"] = zoomProbe.summary
                state["zoomMode"] = zoomProbeMode
                state["zoomStyle"] = zoomProbeStyle
                state["zoomStyleReady"] = zoomProbeStyleReady
                state["zoomFullyRendered"] = zoomProbeFullyRendered
            }
            DispatchQueue.main.async { [weak self] in self?.overlay.recordCamera(state) }
            if let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
               let bytes = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) {
                try? bytes.write(to: folder.appendingPathComponent("appearance-probe.json"), options: .atomic)
            }
        }
    }
#endif

#if DEBUG
    func recordCameraSample(_ map: MLNMapView) {
        guard let index = cameraTransitions.indices.last else { return }
        let elapsed = CACurrentMediaTime() - cameraTransitions[index].started
        let last = cameraTransitions[index].samples.last
        let hasCompletion = (last?["t"] ?? -1) >= cameraTransitions[index].duration &&
            abs((last?["zoom"] ?? -100) - cameraTransitions[index].targetZoom) < 0.01
        guard elapsed <= cameraTransitions[index].duration + 0.3 || !hasCompletion else { return }
        let sample = ["t": elapsed, "zoom": map.zoomLevel,
            "latitude": map.centerCoordinate.latitude, "longitude": map.centerCoordinate.longitude,
            "pitch": map.camera.pitch]
        if cameraTransitions[index].samples.count >= 240 { cameraTransitions[index].samples.removeLast() }
        cameraTransitions[index].samples.append(sample)
    }

    func recordPreviewCamera(_ map: MLNMapView, fullyRendered: Bool) {
        let arguments = ProcessInfo.processInfo.arguments
        guard fullyRendered, (model.selectedRoute != nil || model.planner.selected != nil), model.selectedVehicleID == nil,
              lastFocusRevision == model.focusRevision,
              let index = arguments.firstIndex(of: "--preview-capture"), arguments.indices.contains(index + 1) else { return }
        let center = map.centerCoordinate
        let signature = "\(model.focusRevision):\(map.contentInset.bottom):\(center.latitude):\(center.longitude):\(map.zoomLevel)"
        guard signature != lastPreviewCameraSignature else { return }
        let coordinates: [Coordinate]
        if case .journey(let points) = model.focus { coordinates = points }
        else { coordinates = model.routePaths.flatMap { $0 } }
        let expected = RouteOverview(coordinates: coordinates,
            viewportWidth: Double(map.bounds.width - map.contentInset.left - map.contentInset.right),
            viewportHeight: Double(map.bounds.height - map.contentInset.top - map.contentInset.bottom), pitch: Double(map.camera.pitch),
            padding: model.planner.selected != nil && !model.planner.started ? 32 : 16,
            signs: signs(among: coordinates), corner: buttonCorner, cornerIsLow: comparingRoutes)
        let state: [String: Any] = ["token": arguments[index + 1], "route": model.selectedRouteName ?? model.planner.destination?.name ?? "",
            "latitude": center.latitude, "longitude": center.longitude, "zoom": map.zoomLevel, "fully_rendered": true,
            "expected_latitude": expected?.center.latitude ?? center.latitude,
            "expected_longitude": expected?.center.longitude ?? center.longitude,
            "expected_zoom": expected?.zoom ?? map.zoomLevel]
        guard let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) else { return }
        try? data.write(to: directory.appendingPathComponent("transit-preview-map.json"), options: .atomic)
        lastPreviewCameraSignature = signature
    }
#endif
}

#if DEBUG
/// Callback cadence is a simulator rendering measurement, not a physical-display FPS claim.
final class ZoomPerformanceProbe {
    private var active = false
    private var mode = "baseline"
    private var began = 0.0
    private var lastFrame = 0.0
    private var frames = 0
    private var gaps: [Double] = []
    private var busTimes: [Double] = []
    private var tickTimes: [Double] = []
    private var encodingTimes: [Double] = []
    private var renderingTimes: [Double] = []
    private var minZoom = 99.0
    private var maxZoom = 0.0
    private(set) var summary: [String: Any] = ["complete": false]
    func begin(mode: String) {
        self.mode = mode; began = CACurrentMediaTime(); lastFrame = 0; frames = 0
        gaps.removeAll(keepingCapacity: true); busTimes.removeAll(keepingCapacity: true)
        tickTimes.removeAll(keepingCapacity: true); encodingTimes.removeAll(keepingCapacity: true)
        renderingTimes.removeAll(keepingCapacity: true); minZoom = 99; maxZoom = 0
        summary = ["mode": mode, "complete": false]; active = true
    }
    func frame(zoom: Double, busEncode: Double) {
        guard active else { return }
        let now = CACurrentMediaTime()
        if lastFrame > 0, gaps.count < 6000 { gaps.append((now - lastFrame) * 1000) }
        lastFrame = now; frames += 1; minZoom = min(minZoom, zoom); maxZoom = max(maxZoom, zoom)
        if busTimes.count < 6000 { busTimes.append(busEncode) }
    }
    func tick(milliseconds: Double) {
        if active, tickTimes.count < 6000 { tickTimes.append(milliseconds) }
    }
    func renderer(encoding: Double, rendering: Double) {
        guard active else { return }
        // MapLibre 6.31's MonotonicTimer duration<double> reports seconds.
        if encoding.isFinite, encoding >= 0, encodingTimes.count < 6000 { encodingTimes.append(encoding * 1000) }
        if rendering.isFinite, rendering >= 0, renderingTimes.count < 6000 { renderingTimes.append(rendering * 1000) }
    }
    func end() {
        guard active else { return }
        active = false
        let elapsed = CACurrentMediaTime() - began
        func stats(_ values: [Double]) -> [String: Any] {
            let ordered = values.sorted()
            let maximum: Double = ordered.last ?? 0
            func percentile(_ p: Double) -> Double {
                ordered.isEmpty ? 0 : ordered[min(ordered.count - 1, Int(Double(ordered.count - 1) * p))]
            }
            return ["samples": ordered.count, "median_ms": percentile(0.5), "p95_ms": percentile(0.95),
                "p99_ms": percentile(0.99), "max_ms": maximum,
                "over_33ms": ordered.filter { $0 > 33.34 }.count, "over_100ms": ordered.filter { $0 > 100 }.count]
        }
        summary = ["mode": mode, "complete": true, "elapsed_seconds": elapsed, "render_callbacks": frames,
            "render_callbacks_per_second": Double(frames) / max(0.001, elapsed), "min_zoom": minZoom, "max_zoom": maxZoom,
            "callback_gap": stats(gaps), "bus_encode": stats(busTimes), "tick": stats(tickTimes),
            "map_encoding": stats(encodingTimes), "map_rendering": stats(renderingTimes)]
    }
}
#endif

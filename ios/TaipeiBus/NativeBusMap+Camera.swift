import SwiftUI
import MapLibre
import CoreLocation
import MetalKit
import TransitCore

// Where the camera looks: the room the panels leave, whole trips, following, a clear view of the bus.
extension NativeBusMap.Coordinator {
    func requestInset(_ inset: UIEdgeInsets, map: MLNMapView) -> Bool {
        if pendingInset == inset, !reduceMotion { return false }
        insetWork?.cancel(); insetWork = nil; pendingInset = nil
        guard map.contentInset != inset else { return false }
        if !positionedInitialCamera || reduceMotion {
            setInset(inset, keepingViewOf: map)
            return true
        }
        // Geometry reports every frame while a panel animates. Apply the final
        // viewport once, so those updates cannot continually cancel camera motion.
        pendingInset = inset
        let work = DispatchWorkItem { [weak self, weak map] in
            guard let self, let map, self.pendingInset == inset else { return }
            self.insetWork = nil
            self.applyPendingInset(map)
        }
        insetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
        return false
    }

    /// Changes the map padding without moving anything on screen. MapLibre keeps the
    /// center coordinate when padding changes, which shifts the whole map in one frame;
    /// re-centering on what is already shown at the new padded center cancels that out.
    /// Any intended reframing then animates from exactly what the rider sees.
    private func setInset(_ inset: UIEdgeInsets, keepingViewOf map: MLNMapView) {
        let bounds = map.bounds
        guard positionedInitialCamera, bounds.width > 0, bounds.height > 0 else {
            map.setContentInset(inset, animated: false); return
        }
        let anchor = CGPoint(x: bounds.minX + inset.left + (bounds.width - inset.left - inset.right) / 2,
                             y: bounds.minY + inset.top + (bounds.height - inset.top - inset.bottom) / 2)
        let coordinate = map.convert(anchor, toCoordinateFrom: map)
        let zoom = map.zoomLevel, direction = map.direction
        map.setContentInset(inset, animated: false)
        guard CLLocationCoordinate2DIsValid(coordinate) else { return }
        map.setCenter(coordinate, zoomLevel: zoom, direction: direction, animated: false)
    }

    func applyPendingInset(_ map: MLNMapView) {
        guard insetWork == nil, let inset = pendingInset else { return }
        pendingInset = nil
        // Padding and a camera flight must not run competing native animations. The
        // padding changes invisibly, then one movement (or a flight already under way,
        // retargeted from where it is now) frames the content for the new viewport.
        let flying = cameraMoving
        setInset(inset, keepingViewOf: map)
        guard flying else { update(location: pendingLocation, viewportChanged: true); return }
        // Re-centering stopped the flight where it was; continue it to the target as
        // framed for the new viewport, decelerating only, so it reads as one motion.
        let token = cameraMoveToken
        refitEasesOut = true
        if let focus = model.focus, !model.mapWasMoved { self.focus(focus, map: map, duration: 0.4) }
        else if let target = lastCameraTarget { moveCamera(savedCamera(target), map: map, duration: 0.4) }
        refitEasesOut = false
        if cameraMoveToken == token { cameraMoving = false; places.flying = false; places.request() }
        lastFocusRevision = model.focusRevision
    }

    func focus(_ focus: MapFocus?, map: MLNMapView, duration: Double = 0.65) {
        guard let focus else { return }
        let wasLeavingCity = lastFocusWasLeavingCity
        if case .leaveCity = focus { lastFocusWasLeavingCity = true }
        else { lastFocusWasLeavingCity = false }
        switch focus {
        case .metroTrain(let id) where model.scheduledTrain(id) != nil:
            guard let train = model.scheduledTrain(id), let pose = train.pose(at: ScheduleClock.now) else { return }
            chaseHeading = nil; chaseOrbit = 0; chaseScale = 1; chaseTurn = 0; chasePinched = false
            moveCamera(MLNMapCamera(lookingAtCenter: pose.coordinate.locationCoordinate, altitude: Self.chaseHeight(train.train), pitch: 62, heading: pose.heading),
                       map: map, duration: 0.8)
        case .metroTrain(let id):
            guard let report = model.metroTrain(id),
                  let pose = MetroTrainProjection.pose(report, network: model.metadata.metro, at: Date()) else { return }
            // Fly in behind the train; the chase camera takes over from there.
            let elevation = PreparedMetroTrain(report: report, network: model.metadata.metro)?.renderPose(at: Date())?.elevation ?? 0
            chaseHeading = nil; chaseOrbit = 0; chaseScale = 1; chaseTurn = 0; chasePinched = false
            let camera = MLNMapCamera(lookingAtCenter: pose.coordinate.locationCoordinate, altitude: elevation < -3 ? 340 : 290,
                pitch: elevation < -3 ? 46 : 62, heading: pose.heading)
            moveCamera(camera, map: map, duration: 0.8)
        case .coordinate(let position):
            showPoint(position, altitude: 700, heading: 0, pitch: 0, map: map, duration: duration)
        case .station(let id):
            guard let station = model.metadata.stations[id] else { return }
            // Keeps the way the rider has turned the map: only the position and scale change.
            showPoint(station.coordinate, altitude: 480, heading: map.direction, pitch: 0, map: map, duration: duration)
        case .userLocation:
            guard let point = model.location.displayCoordinate, point.isInTaiwan else { return }
            let heading = model.userMapMode == .heading ? model.location.currentHeading ?? map.direction : 0
            let walking = model.activeWalkingIndex != nil || model.stationWalk.isActive
            showPoint(point, altitude: walking ? 350 : 600, heading: heading,
                      pitch: walking ? 0 : model.userMapMode == .heading ? 45 : 0,
                      map: map, duration: duration)
        case .vehicle(let id):
            guard let bus = model.snapshot.vehicles.first(where: { $0.id == id }) else { return }
            let position = buses?.pose(id: id, time: CACurrentMediaTime(), now: Date())?.coordinate ?? bus.coordinate
            if model.cityFleetMode, cityCamera == nil { cityCamera = savedCamera(map.camera) }
            moveCamera(MLNMapCamera(lookingAtCenter: position.locationCoordinate,
                                      altitude: 245, pitch: 57, heading: map.direction),
                       map: map, duration: duration)
        case .route(let id):
            var coordinates = model.metadata.displayPaths(routeID: id, direction: model.direction,
                                                           allVariants: model.allRouteVariants).flatMap { $0 }
            if coordinates.isEmpty {
                coordinates = model.metadata.displayStops(routeID: id, direction: model.direction,
                                                           allVariants: model.allRouteVariants).map(\.coordinate)
            }
            if coordinates.isEmpty { coordinates = model.routeVehicles().map(\.coordinate) }
            if model.planner.selected == nil { coordinates += model.routeMapVehicles.filter { $0.hasReliablePosition(at: Date()) }.map(\.coordinate) }
            if let camera = fittedCamera(coordinates, map: map) { moveCamera(camera, map: map, duration: duration) }
        case .journey(let coordinates):
            if let camera = fittedCamera(coordinates, map: map) { moveCamera(camera, map: map, duration: duration) }
        case .cityOverview:
            if beforeCityCamera == nil {
                beforeCityCamera = savedCamera(wasLeavingCity ? lastCameraTarget ?? map.camera : map.camera)
            }
            cityCamera = nil
            let points = model.cityVehicles.map(\.coordinate)
            let defaults = [Coordinate(latitude: 24.99, longitude: 121.43), Coordinate(latitude: 25.15, longitude: 121.68)]
            if let camera = fittedCamera(points.isEmpty ? defaults : RouteOverview.core(of: points), map: map, pitch: 0) {
                cityCamera = savedCamera(camera)
                moveCamera(camera, map: map, duration: duration)
            }
        case .returnToCity:
            let target = lastCameraTargetRevision == model.focusRevision ? lastCameraTarget : cityCamera
            if let target { moveCamera(savedCamera(target), map: map, duration: duration) }
        case .leaveCity:
            // A panel can finish resizing after restoration has started. Keep
            // its target even after clearing the city browsing session.
            let target = lastCameraTargetRevision == model.focusRevision ? lastCameraTarget : beforeCityCamera
            if let target { moveCamera(savedCamera(target), map: map, duration: duration) }
            cityCamera = nil; beforeCityCamera = nil
        }
    }
    func savedCamera(_ camera: MLNMapCamera) -> MLNMapCamera {
        MLNMapCamera(lookingAtCenter: camera.centerCoordinate, altitude: camera.altitude, pitch: camera.pitch, heading: camera.heading)
    }

    private func showPoint(_ point: Coordinate, altitude: Double, heading: Double, pitch: Double,
                           map: MLNMapView, duration: Double) {
        moveCamera(MLNMapCamera(lookingAtCenter: point.locationCoordinate, altitude: altitude, pitch: pitch, heading: heading),
                   map: map, duration: duration)
    }

    func moveCamera(_ camera: MLNMapCamera, map: MLNMapView, duration: Double) {
        lastCameraTarget = savedCamera(camera); lastCameraTargetRevision = model.focusRevision
        let targetZoom = MLNZoomLevelForAltitude(camera.altitude, camera.pitch, camera.centerCoordinate.latitude, map.bounds.size)
        let travel = min(1.4, abs(targetZoom - map.zoomLevel) * 0.14 + 0.2)
        let seconds = reduceMotion ? 0 : max(duration, travel)
        cameraMoveToken += 1
        let token = cameraMoveToken
        cameraMoving = seconds > 0
        places.flying = cameraMoving
        if cameraMoving { places.suspend() }
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--test-transitions") {
            if let index = cameraTransitions.indices.last, cameraTransitions[index].revision == model.focusRevision {
                cameraTransitions[index].duration = reduceMotion ? 0 : CACurrentMediaTime() - cameraTransitions[index].started + seconds
                cameraTransitions[index].targetZoom = targetZoom
            } else {
                cameraTransitions.append(CameraTransitionTrace(started: CACurrentMediaTime(), revision: model.focusRevision,
                    duration: seconds, targetZoom: targetZoom))
            }
            if cameraTransitions.count > 8 { cameraTransitions.removeFirst() }
            recordCameraSample(map)
        }
#endif
        // A flight retargeted mid-way is already moving; easing in again would visibly stall it.
        map.setCamera(camera, withDuration: seconds,
            animationTimingFunction: CAMediaTimingFunction(name: refitEasesOut ? .easeOut : .easeInEaseOut)) { [weak self, weak map] in
            guard let self, let map, self.cameraMoveToken == token else { return }
            self.cameraMoving = false
            self.places.flying = false
            self.places.request()
            self.followSuspendedUntil = CACurrentMediaTime() + 0.04
            self.applyPendingInset(map)
        }
    }

    /// The names standing on a trip's ends: its destination and the stops to board and leave at, so one
    /// at the side of the screen shows whole.
    func signs(among coordinates: [Coordinate]) -> [RouteOverview.Sign] {
        guard let trip = model.planner.selected else { return [] }
        // 12-point type; the map's own 12-point side inset counts as room.
        func sign(_ name: String, at place: Coordinate, widest: Double) -> RouteOverview.Sign? {
            guard coordinates.contains(where: { $0.distance(to: place) < 80 }) else { return nil }
            return .init(place: place, halfWidth: min(widest, name.reduce(0.0) { $0 + ($1.isASCII ? 6.8 : 12) }) / 2 - 4)
        }
        let stops = trip.rides.flatMap { [$0.boarding, $0.alighting] }
        return [model.planner.destination.flatMap { sign($0.localizedName, at: $0.coordinate, widest: 120) }].compactMap { $0 }
            + stops.compactMap { sign(AppText.text("上車") + " · " + $0.localizedName, at: $0.coordinate, widest: 90) }
    }
    /// The two round buttons at the top right, with half a pin beside them. While routes are compared only the
    /// location button is over the map, low at the right above the panel.
    var buttonCorner: (width: Double, height: Double) { comparingRoutes ? (68, 72) : (68, 130) }
    var comparingRoutes: Bool { model.planner.selected != nil && !model.planner.started }
    private func fittedCamera(_ coordinates: [Coordinate], map: MLNMapView, pitch requestedPitch: Double? = nil) -> MLNMapCamera? {
        let routePreview = model.planner.selected != nil && !model.planner.started
        let pitch = requestedPitch ?? (routePreview || model.stationBrowsing || model.activeWalkingIndex != nil || model.stationWalk.isActive ? 0 : 35)
        let width = Double(map.bounds.width - map.contentInset.left - map.contentInset.right)
        let height = Double(map.bounds.height - map.contentInset.top - map.contentInset.bottom)
        guard let overview = RouteOverview(coordinates: coordinates,
            viewportWidth: width, viewportHeight: height, pitch: pitch,
            padding: routePreview ? RouteOverview.previewPadding(width: width, height: height) : 16,
            signs: signs(among: coordinates), corner: buttonCorner, cornerIsLow: comparingRoutes) else { return nil }
        // Convert the existing verified framing to one camera, so center, zoom,
        // tilt and padding travel together instead of two instantaneous moves.
        let altitude = MLNAltitudeForZoomLevel(overview.zoom, pitch, overview.center.latitude, map.bounds.size)
        return MLNMapCamera(lookingAtCenter: overview.center.locationCoordinate, altitude: altitude, pitch: pitch, heading: 0)
    }
    func followAim(_ pose: VehiclePose, at now: CFTimeInterval, dt: Double) -> Coordinate {
        let resumed = now - lastFollowTime > 0.2
        if resumed { followEngagedAt = now }
        if followLeadID != pose.id {
            followLeadID = pose.id; followLeadEast = 0; followLeadNorth = 0; followSpeed = 0; followLastPoint = nil
        }
        if let last = followLastPoint, !resumed {
            let speed = min(25, last.distance(to: pose.coordinate) / dt)
            followSpeed += (speed - followSpeed) * (1 - exp(-dt / 0.8))
        }
        followLastPoint = pose.coordinate
        let lead = min(26, followSpeed * 2.2), radians = pose.heading * .pi / 180
        let ease = 1 - exp(-dt / 0.9)
        followLeadEast += (sin(radians) * lead - followLeadEast) * ease
        followLeadNorth += (cos(radians) * lead - followLeadNorth) * ease
        return Coordinate(latitude: pose.coordinate.latitude + followLeadNorth / 111_320,
                          longitude: pose.coordinate.longitude + followLeadEast / (111_320 * cos(pose.coordinate.latitude * .pi / 180)))
    }
    /// A high-speed train is 300 m long and covers 80 m a second: it is watched from higher up.
    private static func chaseHeight(_ train: ScheduledTrain) -> Double { train.kind == .hsr ? 900 : train.kind != nil ? 520 : 320 }
    func chaseCamera(_ camera: MLNMapCamera, pose: VehiclePose, speed: Double, trainID: String, at date: Date, dt: Double) -> MLNMapCamera {
        let center = Coordinate(latitude: camera.centerCoordinate.latitude, longitude: camera.centerCoordinate.longitude)
        if reduceMotion { camera.centerCoordinate = pose.coordinate.locationCoordinate; return camera }
        func ease(_ seconds: Double) -> Double { 1 - exp(-dt / seconds) }
        func wrap(_ angle: Double) -> Double { (angle + 540).truncatingRemainder(dividingBy: 360) - 180 }
        let scheduled = model.scheduledTrain(trainID)
        let standing = scheduled.map { $0.position(at: ScheduleClock.now)?.atPlatform ?? true }
            ?? model.metroTrain(trainID)?.state(network: model.metadata.metro, at: date)?.atPlatform ?? false
        let underground = pose.elevation < -3
        chaseOrbit = standing ? wrap(chaseOrbit + dt * 5) : wrap(chaseOrbit) * exp(-dt / 1.6)
        if chasePinched {
            // The view the rider turned to is kept; the slight turn of an ordinary pinch swings back.
            let turned = wrap(camera.heading - pose.heading - chaseOrbit)
            chaseTurn = abs(turned) > 20 ? turned : 0
            chaseHeading = camera.heading
        }
        let current = chaseHeading ?? camera.heading
        let heading = current + wrap(pose.heading + chaseOrbit + chaseTurn - current) * ease(1.4)
        chaseHeading = heading
        camera.heading = (heading + 360).truncatingRemainder(dividingBy: 360)
        let pitch: Double = underground ? 46 : standing ? 54 : 62
        camera.pitch += CGFloat(pitch - Double(camera.pitch)) * CGFloat(ease(1.2))
        let framing: Double = scheduled.map { Self.chaseHeight($0.train) * (standing ? 1.3 : 1) } ?? (standing ? 430 : underground ? 340 : 290)
        // Picking the train up again after a pinch, the camera keeps the distance the rider chose.
        if chasePinched { chasePinched = false; chaseScale = min(4, max(0.5, camera.altitude / framing)) }
        let altitude = framing * chaseScale
        camera.altitude += (altitude - camera.altitude) * ease(1.8)
        // More of the track ahead the faster it runs, so the view leaves the station as gently as the train.
        let lead = min(32, speed * 2.4), radians = pose.heading * .pi / 180
        let ahead = Coordinate(latitude: pose.coordinate.latitude + cos(radians) * lead / 111_320,
                               longitude: pose.coordinate.longitude + sin(radians) * lead / (111_320 * cos(pose.coordinate.latitude * .pi / 180)))
        camera.centerCoordinate = center.interpolate(to: ahead, fraction: ease(0.25)).locationCoordinate
        return camera
    }

    func keepSelectedVehicleVisible(_ map: MLNMapView, at time: CFTimeInterval) {
        guard model.following, !model.mapWasMoved, model.userMapMode == .free,
              let vehicle = model.selectedVehicle,
              map.zoomLevel >= 15, map.camera.pitch > 1,
              time - lastVisibilityCheck >= 1.5 else { return }
        let point = buses?.pose(id: vehicle.id, time: time, now: Date())?.coordinate ?? vehicle.coordinate
        if visibilityVehicleID == vehicle.id, let previous = lastVisibilityTarget,
           previous.distance(to: point) < 25, time - lastVisibilityCheck < 10 { return }
        lastVisibilityCheck = time; lastVisibilityTarget = point; visibilityVehicleID = vehicle.id
        func coordinates(_ polygon: MLNPolygon) -> [Coordinate] {
            var points = Array(repeating: CLLocationCoordinate2D(), count: Int(polygon.pointCount))
            polygon.getCoordinates(&points, range: NSRange(location: 0, length: points.count))
            return points.map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
        }
        // Only buildings between the camera and the bus can hide it: on screen that is the
        // band below and beside the bus. Querying just that band keeps the check off the frame budget.
        let busPoint = map.convert(point.locationCoordinate, toPointTo: map)
        let band = CGRect(x: busPoint.x - 170, y: busPoint.y - 40, width: 340, height: map.bounds.maxY - busPoint.y + 40)
            .intersection(map.bounds)
        guard !band.isNull, !band.isEmpty else { return }
        let features = map.visibleFeatures(in: band, styleLayerIdentifiers: Set(["building-3d"]))
        var footprints = features.flatMap { feature -> [MapBuilding] in
            let value = feature.attribute(forKey: "render_height")
            let height = (value as? NSNumber)?.doubleValue ?? Double(value as? String ?? "") ?? 0
            let baseHeight = (feature.attribute(forKey: "render_min_height") as? NSNumber)?.doubleValue ?? 0
            guard height > 2 else { return [] }
            let polygons: [MLNPolygon]
            if let polygon = feature as? MLNPolygon { polygons = [polygon] }
            else if let multi = feature as? MLNMultiPolygon { polygons = multi.polygons }
            else { return [] }
            return polygons.map { polygon in
                MapBuilding(rings: [coordinates(polygon)] + (polygon.interiorPolygons ?? []).map(coordinates), height: height, baseHeight: baseHeight)
            }
        }
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--test-occlusion"), visibilityAdjustments == 0 {
            let meters = 1 / 111_320.0
            footprints = [MapBuilding(rings: [[
                Coordinate(latitude: point.latitude - 35 * meters, longitude: point.longitude - 12 * meters),
                Coordinate(latitude: point.latitude - 35 * meters, longitude: point.longitude + 12 * meters),
                Coordinate(latitude: point.latitude - 12 * meters, longitude: point.longitude + 12 * meters),
                Coordinate(latitude: point.latitude - 12 * meters, longitude: point.longitude - 12 * meters)
            ]], height: 90)]
        }
#endif
        let camera = map.camera
        if footprints.isEmpty { lastVisibilityTarget = nil; return }
        guard CameraVisibility.isBlocked(target: point, altitude: camera.altitude, heading: camera.heading,
                                         pitch: camera.pitch, buildings: footprints) else { return }
        let angle = CameraVisibility.clearAngle(target: point, altitude: camera.altitude, heading: camera.heading,
                                               pitch: camera.pitch, buildings: footprints)
        camera.heading = reduceMotion ? camera.heading : angle.heading
        consecutiveVisibilityAdjustments = time - lastVisibilityAdjustmentAt < 8 ? consecutiveVisibilityAdjustments + 1 : 1
        lastVisibilityAdjustmentAt = time; lastVisibilityTarget = nil
        camera.pitch = reduceMotion || consecutiveVisibilityAdjustments >= 3 ? 0 : angle.pitch
        camera.centerCoordinate = point.locationCoordinate
        camera.altitude = MLNAltitudeForZoomLevel(map.zoomLevel, camera.pitch, point.latitude, map.bounds.size)
        visibilityAdjustments += 1
        moveCamera(camera, map: map, duration: 0.5)
    }
}

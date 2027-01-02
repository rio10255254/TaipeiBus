import SwiftUI
import MapLibre
import CoreLocation
import MetalKit
import TransitCore

struct NativeBusMap: UIViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    @ObservedObject var stationWalk: StationWalkingNavigation
    let location: Coordinate?
    let bottomInset: CGFloat
    let topInset: CGFloat
    let reduceMotion: Bool
    let selectionOverlay: MapSelectionOverlay

    func makeCoordinator() -> Coordinator { Coordinator(model: model, overlay: selectionOverlay) }

    func makeUIView(context: Context) -> MLNMapView {
        let style = Bundle.main.url(forResource: "taipei", withExtension: "json")
        let map = MLNMapView(frame: .zero, styleURL: style)
        context.coordinator.darkMode = colorScheme == .dark
        map.delegate = context.coordinator
        map.maximumZoomLevel = 20
        map.minimumZoomLevel = RouteOverview.minimumZoom
        map.automaticallyAdjustsContentInset = false
        map.showsUserLocation = false // A single Core Location service owns permission and location requests.
        map.showsLogoView = false
        // Until the style draws, show the map's own ground (the launch screen's colour) instead of black.
        map.backgroundColor = UIColor(named: "LaunchBackground")
        map.attributionButtonPosition = .bottomLeft
        map.attributionButtonMargins = CGPoint(x: 16, y: 12)
        // Keep the OpenStreetMap credit, but as quiet as Apple's legal link.
        map.attributionButton.tintColor = .tertiaryLabel
        map.attributionButton.maximumContentSizeCategory = .large
        // The compass appears under the right-hand control stack, as in Apple Maps.
        map.compassViewPosition = .topRight
        map.compassViewMargins = CGPoint(x: 20, y: 116)
        map.compassView.accessibilityIdentifier = "map-compass"
        map.compassView.image = Self.compassImage(dark: colorScheme == .dark, size: map.compassView.bounds.size)
        context.coordinator.compassDark = colorScheme == .dark
        // An altitude camera needs a laid-out viewport; zoom is safe before SwiftUI sizes the view.
        map.setCenter(Coordinate.serviceCenter.locationCoordinate, zoomLevel: 17.2, animated: false)
        context.coordinator.attach(map)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.selectBus(_:)))
        tap.delegate = context.coordinator
        // Let the map's double-tap zoom win, while a single tap can select a 3D vehicle.
        for recognizer in map.gestureRecognizers ?? [] {
            if let existing = recognizer as? UITapGestureRecognizer, existing.numberOfTapsRequired == 2 { tap.require(toFail: existing) }
        }
        map.addGestureRecognizer(tap)
        return map
    }

    /// A pale disc with a red north needle, in the family of the other round map controls;
    /// the library's own black dial belonged to another app.
    static func compassImage(dark: Bool, size: CGSize) -> UIImage {
        let side = max(40, min(size.width, size.height))
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
            let disc = CGRect(x: 0, y: 0, width: side, height: side).insetBy(dx: 3, dy: 3)
            let canvas = context.cgContext
            canvas.saveGState()
            canvas.setShadow(offset: CGSize(width: 0, height: 1), blur: 2.5, color: UIColor.black.withAlphaComponent(0.22).cgColor)
            (dark ? UIColor(white: 0.2, alpha: 0.96) : UIColor(white: 1, alpha: 0.96)).setFill()
            canvas.fillEllipse(in: disc)
            canvas.restoreGState()
            let middle = side / 2, reach = side * 0.29, half = side * 0.1
            func needle(tip: CGFloat, _ color: UIColor) {
                let path = UIBezierPath()
                path.move(to: CGPoint(x: middle, y: tip))
                path.addLine(to: CGPoint(x: middle + half, y: middle)); path.addLine(to: CGPoint(x: middle - half, y: middle))
                path.close(); color.setFill(); path.fill()
            }
            needle(tip: middle - reach, .systemRed)
            needle(tip: middle + reach, dark ? UIColor(white: 0.72, alpha: 1) : UIColor(white: 0.55, alpha: 1))
        }
    }

    func updateUIView(_ map: MLNMapView, context: Context) {
        context.coordinator.model = model
        context.coordinator.reduceMotion = reduceMotion
        context.coordinator.darkMode = colorScheme == .dark
        if context.coordinator.compassDark != (colorScheme == .dark) {
            context.coordinator.compassDark = colorScheme == .dark
            map.compassView.image = Self.compassImage(dark: colorScheme == .dark, size: map.compassView.bounds.size)
        }
        if !model.isActive { context.coordinator.resetPacing() }
        let inset = UIEdgeInsets(top: topInset, left: 12, bottom: bottomInset, right: 12)
        let viewportChanged = context.coordinator.requestInset(inset, map: map)
        context.coordinator.update(location: location, viewportChanged: viewportChanged)
    }

    static func dismantleUIView(_ map: MLNMapView, coordinator: Coordinator) {
        coordinator.stop()
        map.delegate = nil
    }

    final class Coordinator: NSObject, MLNMapViewDelegate, UIGestureRecognizerDelegate {
        var model: TransitAppModel
        var reduceMotion = false
        var darkMode = false
        /// Which appearance the compass was last drawn for.
        var compassDark: Bool?
        weak var map: MLNMapView?
        var buses: NativeBusLayer?
        var trains: NativeBusLayer?
        var metroSource: MLNShapeSource?
        var metroStationsSource: MLNShapeSource?
        var metroExitsSource: MLNShapeSource?
        var railSource: MLNShapeSource?
        var railStationsSource: MLNShapeSource?
        var lastRailKey = ""
        var lastMetroKey = ""
        var lastMetroTrainKey = ""
        var lastMetroFocusKey = ""
        var metroFocusKey: String {
            if model.planner.selected != nil, !model.planner.started,
               model.selectedVehicleID == nil, model.selectedTrainID == nil { return "dim" }
            let busRoute = model.selectedRoute.map { $0.mode == .bus } ?? false
            let busTrip = model.planner.selected.map { option in option.rides.allSatisfy { !$0.route.mode.isMetro } } ?? false
            if busRoute || busTrip || model.selectedVehicleID != nil { return "dim" }
            let lines = metroFocusLines
            return lines.isEmpty ? "full" : "focus:" + lines.sorted().joined(separator: ",")
        }
        /// The metro lines that matter right now: the selected train's line, a selected metro
        /// route, or the lines a planned trip rides. Every other line steps back.
        var metroFocusLines: Set<String> { model.metadata.metro.sharingTrack(metroChosenLines) }
        private var metroChosenLines: Set<String> {
            let metro = model.metadata.metro
            if let train = model.metroTrain(model.selectedTrainID), let pattern = metro.pattern(train.patternID, direction: train.direction) {
                return [pattern.lineID]
            }
            if let train = model.scheduledTrain(model.selectedTrainID), train.train.kind == nil { return [train.train.lineID] }
            if let route = model.selectedRoute, route.mode != .bus {
                return Set(model.metadata.variants(routeID: route.id).compactMap { variant in
                    metro.patterns.first { $0.id == variant.id }?.lineID
                })
            }
            guard let option = model.planner.selected else { return [] }
            return Set(option.rides.filter { $0.route.mode != .bus }.compactMap { ride in
                metro.pattern(ride.route.id, direction: ride.direction)?.lineID
            })
        }
        let places = ViewportPlaceRenderer()
        /// Whether the map has been drawn whole once since its style was loaded.
        private var streetsArrived = false
        private var streetCheck: Task<Void, Never>?
        private var displayLink: CADisplayLink?
        private var pacing = FramePacingWindow()
        private let previousBatteryMonitoring = UIDevice.current.isBatteryMonitoringEnabled
        func resetPacing() { pacing.reset() }
        private var lastSnapshotRevision = -1
        private var lastRouteKey = ""
        private var lastVehicleKey = ""
        var lastFocusRevision = -1
        var lastFollowTime: CFTimeInterval = 0
        private var lastTickTime: CFTimeInterval = 0
        var followSuspendedUntil: CFTimeInterval = 0
        var cameraMoving = false
        var cameraMoveToken = 0
        private var lastPowerCheck: CFTimeInterval = 0
        private var lastPreferredRate = 0
        /// The highest rate now: the screen's, or 60 Hz in Low Power Mode or on a hot phone.
        private var rateCap = 60
        /// Until when something on the map moves every frame (the camera, the location marker).
        private var fullRateUntil: CFTimeInterval = 0
        /// When a lower rate was first enough; it is applied after half a second, so a pause
        /// between two movements does not drop the rate and raise it again.
        private var lowerRateSince: CFTimeInterval?
        private static let frameRates = [10, 15, 20, 30, 40, 60, 80, 120]
        private var lastMotionSetting: Bool?
        var lastNearbyUpdate: CFTimeInterval = 0
        var lastNearbyCenter: Coordinate?
        private var lastStationSearchKey = ""
        private var lastStationBrowsing: Bool?
        private var lastJourneyStationFocus: Bool?
        var buildingOpacity = 1.0
        private var buildingOpacityTarget = 1.0
        private var buildingLayer: MLNFillExtrusionStyleLayer?
        private var lastStationID: String?
        var pendingLocation: Coordinate?
        private var routeSource: MLNShapeSource?
        private var walkingSource: MLNShapeSource?
        var tripStopsSource: MLNShapeSource?
        private var stationSource: MLNShapeSource?
        let locationMarker = DeviceLocationMarker()
        private var locationMotion = DeviceLocationMotion()
        var nearbySource: MLNShapeSource?
        var bikeSource: MLNShapeSource?
        private var cyclingSource: MLNShapeSource?
        private var drivingSource: MLNShapeSource?
        var lastBikeKey = ""
        let overlay: MapSelectionOverlay
        private var lastMetadataCount = -1
        var cityCamera: MLNMapCamera?
        var beforeCityCamera: MLNMapCamera?
        var lastCameraTarget: MLNMapCamera?
        var lastCameraTargetRevision = -1
        var lastFocusWasLeavingCity = false
        var insetWork: DispatchWorkItem?
        var pendingInset: UIEdgeInsets?
        var refitEasesOut = false
        var lastVisibilityCheck: CFTimeInterval = 0
        var lastVisibilityTarget: Coordinate?
        var visibilityVehicleID: String?
        var visibilityAdjustments = 0
        var consecutiveVisibilityAdjustments = 0
        var lastVisibilityAdjustmentAt: CFTimeInterval = 0
#if DEBUG
        var lastTestCameraAt: CFTimeInterval = 0
        let zoomProbe = ZoomPerformanceProbe()
        private var zoomProbeObserver: NSObjectProtocol?
        var zoomProbeVisibility: [String: Bool] = [:]
        var zoomProbeCamera: MLNMapCamera?
        var zoomProbeMode = "baseline"
        var zoomProbeStyle = "bounded"
        var zoomProbeStyleReady = true
        var zoomProbeFullyRendered = false
        struct CameraTransitionTrace {
            let started: CFTimeInterval
            let revision: Int
            var duration: Double
            var targetZoom: Double
            var samples: [[String: Double]] = []
        }
        var cameraTransitions: [CameraTransitionTrace] = []
#endif
        var positionedInitialCamera = false
        private var lastAppearance: LiveSettings.Appearance?
        private var lastDarkMode: Bool?
        private var lastLanguage: AppLanguage?
        var dayPaints: [String: [String: NSExpression]] = [:]
#if DEBUG
        var lastPreviewCameraSignature = ""
#endif

        init(model: TransitAppModel, overlay: MapSelectionOverlay) { self.model = model; self.overlay = overlay }
        func attach(_ map: MLNMapView) {
            self.map = map
            map.addSubview(locationMarker)
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            let rate = Float(fullFrameRate)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: rate, preferred: rate)
            map.preferredFramesPerSecond = MLNMapViewPreferredFramesPerSecond(rawValue: Int(rate))
            lastPreferredRate = Int(rate); rateCap = Int(rate)
            link.add(to: .main, forMode: .common)
            displayLink = link
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--test-zoom-performance") {
                zoomProbeObserver = NotificationCenter.default.addObserver(forName: Notification.Name("zoom-performance-control"),
                    object: nil, queue: .main) { [weak self] note in
                    guard let mode = note.object as? String else { return }
                    self?.setZoomProbeMode(mode)
                }
            }
#endif
        }
        /// ProMotion screens run the map, the 3D buses and the camera at up to 120 Hz.
        private var fullFrameRate: Int { min(120, max(60, UIScreen.main.maximumFramesPerSecond)) }

        /// How often the map is drawn: the full rate while the camera moves or follows something,
        /// the location marker glides or a selection animates; otherwise only as often as what is on
        /// screen moves a fraction of a point. Each frame renders the whole map, so a map at rest
        /// with buses creeping across it no longer holds a ProMotion screen at 120 Hz.
        private func applyFrameRate(_ link: CADisplayLink, _ map: MLNMapView, now: CFTimeInterval, date: Date) {
            let busy = cameraMoving || places.interacting || now < fullRateUntil || model.following || model.followingTrain
#if DEBUG
            MotionCostProbe.shared.mapRateBusy = busy
#endif
            var rate = rateCap
            if !busy {
                let intervals = [buses?.redrawInterval(time: now, now: date), trains?.redrawInterval(time: now, now: date)].compactMap { $0 }
                let needed = intervals.min().map { 1 / $0 } ?? 0
                rate = min(rateCap, Self.frameRates.first { Double($0) >= needed } ?? rateCap)
            }
            if rate < lastPreferredRate {
                let since = lowerRateSince ?? now
                lowerRateSince = since
                guard now - since >= 0.5 else { return }
            }
            lowerRateSince = nil
            guard rate != lastPreferredRate else { return }
            setFrameRate(rate, link: link, map: map)
        }
        private func setFrameRate(_ rate: Int, link: CADisplayLink, map: MLNMapView) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(max(10, rate / 2)), maximum: Float(rate), preferred: Float(rate))
            map.preferredFramesPerSecond = MLNMapViewPreferredFramesPerSecond(rawValue: rate)
            lastPreferredRate = rate
#if DEBUG
            MotionCostProbe.shared.mapRate = rate
#endif
        }
        /// A gesture or a flight starts: the full rate from its first frame.
        private func raiseFrameRate() {
            fullRateUntil = max(fullRateUntil, CACurrentMediaTime() + 0.3)
            lowerRateSince = nil
            guard let link = displayLink, let map, lastPreferredRate != rateCap else { return }
            setFrameRate(rateCap, link: link, map: map)
        }
        func stop() {
            pacing.reset()
            UIDevice.current.isBatteryMonitoringEnabled = previousBatteryMonitoring
            insetWork?.cancel(); insetWork = nil; pendingInset = nil
            places.stop()
            displayLink?.invalidate(); displayLink = nil
#if DEBUG
            if let zoomProbeObserver { NotificationCenter.default.removeObserver(zoomProbeObserver) }
            zoomProbeObserver = nil
#endif
        }
        deinit { displayLink?.invalidate() }

#if DEBUG
        private var previewCameraSet = false
#endif
        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            installMetro(style)
            streetsArrived = false
            let streets = Set(style.layers.compactMap { layer -> String? in
                guard let drawn = layer as? MLNForegroundStyleLayer, drawn.sourceIdentifier == "openmaptiles",
                      layer is MLNLineStyleLayer || layer.identifier.hasPrefix("water") else { return nil }
                return layer.identifier
            })
            streetCheck?.cancel()
            streetCheck = Task { @MainActor [weak self, weak mapView] in
                // A moving map is never "fully rendered", so what counts is whether any street or water is on it.
                try? await Task.sleep(for: .seconds(5))
                while !Task.isCancelled {
                    guard let self, let mapView else { return }
                    // A band across the middle: a whole city of streets is slow to read out, and one is enough.
                    let band = mapView.bounds.insetBy(dx: 0, dy: mapView.bounds.height * 0.42)
                    if self.streetsArrived || !mapView.visibleFeatures(in: band, styleLayerIdentifiers: streets).isEmpty {
                        self.streetsArrived = true
                        if self.model.mapSlow { self.model.mapSlow = false }
                        return
                    }
                    if !self.model.mapSlow { self.model.mapSlow = true }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            places.travelling = { [weak self] in
                guard let self else { return false }
                let planner = self.model.planner
                return (planner.selected != nil && !planner.arrived) || self.model.stationWalk.isActive
                    || self.model.selectedRouteID != nil || self.model.selectedVehicleID != nil
            }
            places.install(map: mapView, style: style)
#if DEBUG
            // A fixed view for the usability pictures: 「--preview-camera 23.7,120.9,7」.
            let arguments = ProcessInfo.processInfo.arguments
            if let at = arguments.firstIndex(of: "--preview-camera"), arguments.indices.contains(at + 1), !previewCameraSet {
                let view = arguments[at + 1].split(separator: ",").compactMap { Double($0) }
                previewCameraSet = view.count >= 3
                if previewCameraSet {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                        self?.model.mapWasMoved = true; self?.model.stopUserTracking()
                        self?.map?.setCenter(CLLocationCoordinate2D(latitude: view[0], longitude: view[1]), zoomLevel: view[2], direction: 0, animated: false)
                        // A fourth and fifth number tilt and turn the view at the same zoom.
                        guard view.count == 5, let map = self?.map else { return }
                        let height = MLNAltitudeForZoomLevel(view[2], CGFloat(view[3]), view[0], map.bounds.size)
                        map.setCamera(MLNMapCamera(lookingAtCenter: CLLocationCoordinate2D(latitude: view[0], longitude: view[1]),
                                                   altitude: height, pitch: CGFloat(view[3]), heading: view[4]), animated: false)
                    }
                }
            }
#endif
            lastAppearance = nil; lastDarkMode = nil
            installRelief(style)
            captureDayPalette(style)
            buildingLayer = style.layer(withIdentifier: "building-3d") as? MLNFillExtrusionStyleLayer
            buildingOpacity = 1; buildingOpacityTarget = 1
            let route = MLNShapeSource(identifier: "selected-route", shape: nil, options: nil)
            style.addSource(route); routeSource = route
            // Apple Maps style transit line: a white casing, the route's own sign
            // colour, and direction chevrons once the street is readable.
            func zoomed(_ stops: [(Double, Double)]) -> NSExpression {
                var json: [Any] = ["interpolate", ["linear"], ["zoom"]]
                for (zoom, value) in stops { json.append(zoom); json.append(value) }
                return NSExpression(mglJSONObject: json)
            }
            let line = MLNLineStyleLayer(identifier: "selected-route-line", source: route)
            line.lineColor = NSExpression(mglJSONObject: ["to-color", ["coalesce", ["get", "color"], RouteTint.general]])
            line.lineWidth = zoomed([(11, 3), (14, 5), (17, 7), (20, 10)])
            line.lineCap = NSExpression(forConstantValue: NSValue(mlnLineCap: .round))
            line.lineJoin = NSExpression(forConstantValue: NSValue(mlnLineJoin: .round))
            let routeCasing = MLNLineStyleLayer(identifier: "selected-route-casing", source: route)
            routeCasing.lineWidth = zoomed([(11, 5.5), (14, 8), (17, 11), (20, 15)])
            routeCasing.lineColor = NSExpression(forConstantValue: UIColor.white)
            routeCasing.lineCap = NSExpression(forConstantValue: NSValue(mlnLineCap: .round))
            routeCasing.lineJoin = NSExpression(forConstantValue: NSValue(mlnLineJoin: .round))
            style.addLayer(routeCasing); style.addLayer(line)
            style.setImage(routeChevron(), forName: "route-chevron")
            let chevrons = MLNSymbolStyleLayer(identifier: "selected-route-arrows", source: route)
            chevrons.minimumZoomLevel = 14.5
            chevrons.symbolPlacement = NSExpression(forConstantValue: NSValue(mlnSymbolPlacement: .line))
            chevrons.symbolSpacing = NSExpression(forConstantValue: 90)
            chevrons.iconImageName = NSExpression(forConstantValue: "route-chevron")
            chevrons.iconRotationAlignment = NSExpression(forConstantValue: NSValue(mlnIconRotationAlignment: .map))
            chevrons.iconAllowsOverlap = NSExpression(forConstantValue: true)
            chevrons.iconIgnoresPlacement = NSExpression(forConstantValue: true)
            chevrons.iconScale = zoomed([(14.5, 0.7), (17, 0.95), (20, 1.3)])
            style.addLayer(chevrons)
            let walking = MLNShapeSource(identifier: "journey-walking", shape: nil, options: nil)
            style.addSource(walking); walkingSource = walking
            // Round caps on a zero-length dash draw Apple Maps style walking dots.
            // Both layers repeat every 12 pt so each dot keeps a white rim.
            let walkingLine = MLNLineStyleLayer(identifier: "journey-walking-line", source: walking)
            walkingLine.lineColor = NSExpression(forConstantValue: UIColor(liveHex: MapChrome.walkingLight))
            walkingLine.lineWidth = NSExpression(forConstantValue: 6)
            walkingLine.lineDashPattern = NSExpression(forConstantValue: [0, 2])
            walkingLine.lineCap = NSExpression(forConstantValue: NSValue(mlnLineCap: .round))
            walkingLine.lineJoin = NSExpression(forConstantValue: NSValue(mlnLineJoin: .round))
            let walkingCasing = MLNLineStyleLayer(identifier: "journey-walking-casing", source: walking)
            walkingCasing.lineWidth = NSExpression(forConstantValue: 9)
            walkingCasing.lineDashPattern = NSExpression(forConstantValue: [0, 12.0 / 9.0])
            walkingCasing.lineColor = NSExpression(forConstantValue: UIColor.white)
            walkingCasing.lineCap = NSExpression(forConstantValue: NSValue(mlnLineCap: .round))
            walkingCasing.lineJoin = NSExpression(forConstantValue: NSValue(mlnLineJoin: .round))
            // Walking guidance must remain legible over roofs and dense road colours, and the names of the
            // streets and shops along it must remain legible over its dots.
            if let names = style.layer(withIdentifier: "highway-name-path") {
                style.insertLayer(walkingCasing, below: names); style.insertLayer(walkingLine, below: names)
            } else { style.addLayer(walkingCasing); style.addLayer(walkingLine) }
            // The ridden part of a YouBike leg: a solid green line, so it reads as a different
            // kind of movement from the walking dots at either end of it.
            let cycling = MLNShapeSource(identifier: "journey-cycling", shape: nil, options: nil)
            style.addSource(cycling); cyclingSource = cycling
            let cyclingCasing = MLNLineStyleLayer(identifier: "journey-cycling-casing", source: cycling)
            cyclingCasing.lineColor = NSExpression(forConstantValue: UIColor.white)
            cyclingCasing.lineWidth = NSExpression(forConstantValue: 9)
            cyclingCasing.lineCap = NSExpression(forConstantValue: NSValue(mlnLineCap: .round))
            cyclingCasing.lineJoin = NSExpression(forConstantValue: NSValue(mlnLineJoin: .round))
            let cyclingLine = MLNLineStyleLayer(identifier: "journey-cycling-line", source: cycling)
            cyclingLine.lineWidth = NSExpression(forConstantValue: 5.5)
            cyclingLine.lineCap = NSExpression(forConstantValue: NSValue(mlnLineCap: .round))
            cyclingLine.lineJoin = NSExpression(forConstantValue: NSValue(mlnLineJoin: .round))
            style.addLayer(cyclingCasing); style.addLayer(cyclingLine)
            // A car's road: solid and without a line's colour, so it is taken for neither a walk nor a metro line.
            let driving = MLNShapeSource(identifier: "journey-driving", shape: nil, options: nil)
            style.addSource(driving); drivingSource = driving
            for (name, width) in [("journey-driving-casing", 9.0), ("journey-driving-line", 5.5)] {
                let line = MLNLineStyleLayer(identifier: name, source: driving)
                line.lineWidth = NSExpression(forConstantValue: width)
                line.lineCap = NSExpression(forConstantValue: NSValue(mlnLineCap: .round))
                line.lineJoin = NSExpression(forConstantValue: NSValue(mlnLineJoin: .round))
                style.addLayer(line)
            }
            let tripStops = MLNShapeSource(identifier: "journey-stops", shape: nil, options: nil)
            style.addSource(tripStops); tripStopsSource = tripStops
            installMarkerImages(style)
            let tripDots = MLNSymbolStyleLayer(identifier: "journey-stop-dots", source: tripStops)
            tripDots.predicate = NSPredicate(format: "waypoint == 0 AND minor == 0 AND icon != 'destination-marker'")
            tripDots.iconImageName = NSExpression(forKeyPath: "icon")
            tripDots.iconAllowsOverlap = NSExpression(forConstantValue: true)
            style.addLayer(tripDots)
            // Seen from across the island a trip is its train; the metro at either end appears in its city.
            let localDots = MLNSymbolStyleLayer(identifier: "journey-local-dots", source: tripStops)
            localDots.predicate = NSPredicate(format: "waypoint == 0 AND minor == 1")
            localDots.minimumZoomLevel = 10
            localDots.iconImageName = NSExpression(forKeyPath: "icon")
            localDots.iconAllowsOverlap = NSExpression(forConstantValue: true)
            style.insertLayer(localDots, below: tripDots)
            // The exit to use matters on the street. Farther out its sign lies under the station's own
            // marker, with only yellow edges showing.
            let entranceSigns = MLNSymbolStyleLayer(identifier: "journey-entrance-signs", source: tripStops)
            entranceSigns.predicate = NSPredicate(format: "waypoint == 3")
            entranceSigns.minimumZoomLevel = 15
            entranceSigns.iconImageName = NSExpression(forKeyPath: "icon")
            entranceSigns.iconAllowsOverlap = NSExpression(forConstantValue: true)
            // Boarding, transfer and alighting stops always show. Intermediate stops appear once
            // the street is close enough and only where they do not crowd each other or an endpoint.
            let waypointDots = MLNSymbolStyleLayer(identifier: "journey-waypoint-dots", source: tripStops)
            waypointDots.predicate = NSPredicate(format: "waypoint == 1")
            waypointDots.minimumZoomLevel = 10.8
            waypointDots.iconImageName = NSExpression(forKeyPath: "icon")
            waypointDots.iconAllowsOverlap = NSExpression(forConstantValue: false)
            waypointDots.iconScale = NSExpression(mglJSONObject:["interpolate",["linear"],["zoom"],10.8,0.5,15,0.85,17,1.0])
            waypointDots.iconPadding = NSExpression(forConstantValue: 2)
            style.insertLayer(waypointDots, below: tripDots)
            let tripNames = MLNSymbolStyleLayer(identifier: "journey-stop-names", source: tripStops)
            let localNames = MLNSymbolStyleLayer(identifier: "journey-local-names", source: tripStops)
            let flaggedNames = MLNSymbolStyleLayer(identifier: "journey-flagged-names", source: tripStops)
            tripNames.predicate = NSPredicate(format: "waypoint == 0 AND minor == 0 AND below == 0")
            flaggedNames.predicate = NSPredicate(format: "waypoint == 0 AND minor == 0 AND below == 1")
            localNames.predicate = NSPredicate(format: "waypoint == 0 AND minor == 1"); localNames.minimumZoomLevel = 10.5
            for names in [tripNames, localNames, flaggedNames] {
                names.text = NSExpression(forKeyPath: "name")
                names.textFontSize = NSExpression(forConstantValue: 12)
                names.maximumTextWidth = NSExpression(forConstantValue: 7)
                names.textFontNames = NSExpression(forConstantValue: ["Noto Sans Regular"])
                names.textColor = NSExpression(forConstantValue: UIColor.darkGray)
                names.textHaloColor = NSExpression(forConstantValue: UIColor.white)
                names.textHaloWidth = NSExpression(forConstantValue: 2)
                // Above the stop as before, or on whichever side the exit sign leaves free.
                names.textVariableAnchor = NSExpression(forConstantValue: ["bottom", "top", "left", "right"])
                // The flag of a walk's end is a tall pin: its name stands above the pin, not across it.
                names.textRadialOffset = NSExpression(mglJSONObject: ["case", ["==", ["get", "icon"], "destination-marker"], 3.1, 1.3])
            }
            flaggedNames.textVariableAnchor = NSExpression(forConstantValue: ["top", "left", "right", "bottom"])
            let waypointNames = MLNSymbolStyleLayer(identifier: "journey-waypoint-names", source: tripStops)
            waypointNames.predicate = NSPredicate(format: "waypoint == 1")
            waypointNames.minimumZoomLevel = 11.5
            waypointNames.text = NSExpression(forKeyPath: "name")
            waypointNames.textFontSize = NSExpression(forConstantValue: 11)
            waypointNames.textFontNames = NSExpression(forConstantValue: ["Noto Sans Regular"])
            waypointNames.textAllowsOverlap = NSExpression(forConstantValue: false)
            waypointNames.textPadding = NSExpression(forConstantValue: 5)
            waypointNames.textTranslation = NSExpression(forConstantValue: NSValue(cgVector: CGVector(dx: 0, dy: -12)))
            // Boarding and alighting names take priority over intermediate labels.
            style.insertLayer(waypointNames, above: tripDots)
            let destinationNames = MLNSymbolStyleLayer(identifier: "journey-destination-name", source: tripStops)
            destinationNames.predicate = NSPredicate(format: "waypoint == 2")
            destinationNames.minimumZoomLevel = 13
            destinationNames.text = NSExpression(forKeyPath: "name")
            destinationNames.textFontSize = NSExpression(forConstantValue: 12)
            destinationNames.textFontNames = NSExpression(forConstantValue: ["Noto Sans Regular"])
            // Above the flag, which stands 34 points tall on its place. An offset, unlike a translation, also
            // moves the space the name reserves, so shop names give way to it.
            destinationNames.textAnchor = NSExpression(forConstantValue: "bottom")
            destinationNames.textOffset = NSExpression(forConstantValue: NSValue(cgVector: CGVector(dx: 0, dy: -3.1)))

            let layer = NativeBusLayer(identifier: "native-buses")
            layer.onError = { [weak self] message in
                DispatchQueue.main.async { self?.model.mapError = message }
            }
            layer.onSelectedPoint = { [weak self, weak mapView] point in
                guard let self, let mapView, self.model.selectedVehicleID != nil else { return }
                let global = point.map { mapView.convert($0, to: nil) }
                DispatchQueue.main.async { [weak self] in self?.overlay.update(global, zoom: mapView.zoomLevel) }
            }
            style.addLayer(layer); buses = layer
            let rail = NativeBusLayer(identifier: "native-metro-trains"); rail.trainMode = true
            rail.onSelectedPoint = { [weak self, weak mapView] point in
                guard let self, let mapView, self.model.selectedTrainID != nil, self.model.mapLabelStation == nil else { return }
                let global = point.map { mapView.convert($0, to: nil) }
                DispatchQueue.main.async { [weak self] in self?.overlay.update(global, zoom: mapView.zoomLevel) }
            }
            style.addLayer(rail); trains = rail
            // An elevated track is drawn as a solid: its stations are named over it, not under it.
            // The topmost layer is placed first, so the exit sign keeps its spot and the name moves aside.
            for id in ["rail-station-names-minor", "rail-station-names-major", "metro-station-names"] {
                if let names = style.layer(withIdentifier: id) { style.removeLayer(names); style.addLayer(names) }
            }
            // So does the flag at the end of the trip: under a viaduct it was not to be seen at all.
            let flags = MLNSymbolStyleLayer(identifier: "journey-destination-flag", source: tripStops)
            flags.predicate = NSPredicate(format: "waypoint == 2 OR icon == 'destination-marker'")
            flags.iconImageName = NSExpression(forKeyPath: "icon")
            flags.iconAllowsOverlap = NSExpression(forConstantValue: true)
            style.addLayer(flags); style.addLayer(destinationNames)
            style.addLayer(localNames); style.addLayer(flaggedNames); style.addLayer(tripNames); style.addLayer(entranceSigns)
            installBikes(style)
            stationSource = addStationLayer(id: "selected-station", style: style)
            let nearby = MLNShapeSource(identifier: "nearby-stations", shape: nil, options: nil)
            style.addSource(nearby); nearbySource = nearby
            let dots = MLNSymbolStyleLayer(identifier: "nearby-station-dots", source: nearby)
            dots.minimumZoomLevel = 15.7
            dots.iconImageName = NSExpression(mglJSONObject: ["coalesce", ["get", "icon"], "station-marker"])
            dots.iconScale = NSExpression(forConstantValue: 0.85)
            dots.iconAllowsOverlap = NSExpression(forConstantValue: true)
            style.addLayer(dots)
            let names = MLNSymbolStyleLayer(identifier: "nearby-station-names", source: nearby)
            names.minimumZoomLevel = 15.7
            names.text = NSExpression(forKeyPath: "name")
            names.textFontSize = NSExpression(forConstantValue: 12)
            names.textFontNames = NSExpression(forConstantValue: ["Noto Sans Regular"])
            names.textColor = NSExpression(forConstantValue: UIColor.darkGray)
            names.textHaloColor = NSExpression(forConstantValue: UIColor.white)
            names.textHaloWidth = NSExpression(forConstantValue: 2)
            names.textTranslation = NSExpression(forConstantValue: NSValue(cgVector: CGVector(dx: 0, dy: 13)))
            style.addLayer(names)
            lastSnapshotRevision = -1; lastRouteKey = ""; lastFocusRevision = -1; lastMetroKey = ""; lastRailKey = ""; lastMetroTrainKey = ""; lastScheduleKey = ""; lastMetroFocusKey = ""
            lastStationBrowsing = nil
            lastJourneyStationFocus = nil
            lastStationID = nil
            lastBikeKey = ""
            update(location: pendingLocation)
            updateNearbyStations(force: true)
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--test-zoom-performance"), let camera = zoomProbeCamera {
                mapView.setCamera(savedCamera(camera), animated: false)
            }
            zoomProbeStyleReady = true
#endif
        }

        var lastScheduleKey = ""
        /// Stop markers take the colour of the route that serves them, like its line.
        var tintedTripIcons: Set<String> = []

        func update(location: Coordinate?, viewportChanged: Bool = false) {
            pendingLocation = location
            displayLink?.isPaused = !model.isActive
            guard let map else { return }
            if !positionedInitialCamera, map.bounds.width > 0, map.bounds.height > 0 {
                positionedInitialCamera = true
                let first = location?.isInTaiwan == true ? location! : Coordinate.serviceCenter
                map.setCamera(MLNMapCamera(lookingAtCenter: first.locationCoordinate,
                                          altitude: 650, pitch: 54, heading: 0), animated: false)
            }
            // Finish an explicit focus even when panels resize during the animation or tiles are still loading.
            // A sheet covering most of the map leaves nothing worth reframing; the map stays still.
            let visibleHeight = map.bounds.height - map.contentInset.top - map.contentInset.bottom
            let preview = model.planner.selected != nil && !model.planner.started
            let minimumHeight = preview ? RouteOverview.minimumPreviewHeight : 220
            let refit = viewportChanged && !model.mapWasMoved && model.focus != nil && Double(visibleHeight) > minimumHeight &&
                (model.selectedVehicleID == nil || model.following)
            let routePreviewCovered = preview && Double(visibleHeight) <= minimumHeight
            if (lastFocusRevision != model.focusRevision || refit), !routePreviewCovered, map.bounds.width > 0, map.bounds.height > 0 {
                focus(model.focus, map: map, duration: lastFocusRevision != model.focusRevision ? 0.65 : 0.38)
                lastFocusRevision = model.focusRevision
            }
            guard buses != nil else { return }
            if let style = map.style, lastAppearance != model.liveSettings.appearance || lastDarkMode != darkMode {
                applyAppearance(style); lastAppearance = model.liveSettings.appearance; lastDarkMode = darkMode
            }
            if let style = map.style, lastLanguage != model.language {
                applyLabelLanguage(style)
                updateNearbyStations(force: true); updateTripStops()
                lastLanguage = model.language
            }
            if let style = map.style { updateTappedPlace(style) }
            guard let buses else { return }
            buses.darkAppearance = darkMode
            if lastMetadataCount != model.metadata.stations.count {
                updateNearbyStations(force: true); lastMetadataCount = model.metadata.stations.count
            }
            let stationKey = "\(model.stationBrowsing):\(model.query):\(model.stationMapResults.map(\.id))"
            if stationKey != lastStationSearchKey { lastStationSearchKey = stationKey; updateNearbyStations(force: true) }
            let routeKey = "dark\(darkMode):\(model.selectedRouteID ?? "all"):\(model.selectedRouteID == nil ? "all" : model.direction):\(model.allRouteVariants):city\(model.cityFleetMode):trip\(model.planner.mapRevision):walk\(model.walkingMapIndex.map { String($0) } ?? "all"):progress\(model.planner.walkingRevision):stationwalk\(model.stationWalk.revision):stops\(model.assistantStopsRevision)"
            let vehicleKey = "\(model.selectedRouteID ?? "all"):\(model.direction):\(model.allRouteVariants):\(model.cityFleetMode):\(model.planner.mapRevision):\(model.selectedVehicleID == nil):anchor\(model.anchorRevision)"
            updateMetro(map: map)
            updateBikes(map: map)
            if lastSnapshotRevision != model.snapshot.revision || vehicleKey != lastVehicleKey || lastMotionSetting != reduceMotion {
                var vehicles = model.snapshot.vehicles
                if model.cityFleetMode { vehicles = model.cityVehicles }
                else if model.selectedRoute != nil {
                    vehicles = model.selectedVehicleID == nil && model.planner.selected == nil ? model.routeMapVehicles : model.routeVehicles()
                }
                else if let trip = model.planner.selected {
                    let rides = model.planner.started ? model.planner.activeRide.map { [$0] } ?? [] : trip.rides
                    let services = rides.map { ($0.direction, model.metadata.routeIDs(serving: $0)) }
                    vehicles = vehicles.filter { bus in services.contains { $0.0 == bus.direction && $0.1.contains(bus.routeID) } }
                }
                if reduceMotion { vehicles = vehicles.map { var bus = $0; bus.path = [bus.coordinate]; return bus } }
                buses.ingest(vehicles, time: CACurrentMediaTime())
                lastSnapshotRevision = model.snapshot.revision
                lastMotionSetting = reduceMotion
                lastVehicleKey = vehicleKey
            }
            if routeKey != lastRouteKey {
                let tripRides = model.planner.started ? model.planner.activeRide.map { [$0] } ?? [] : model.planner.selected?.rides ?? []
                let lines: [(path: [Coordinate], name: String)] = model.selectedRouteID != nil
                    ? model.routePaths.map { (path: $0, name: model.selectedRoute?.name ?? "") }
                    : tripRides.filter { $0.coordinates.count >= 2 }.map { (path: $0.coordinates, name: $0.route.name) }
                let features = lines.map { line -> MLNPolylineFeature in
                    var coordinates = line.path.map(\.locationCoordinate)
                    let feature = MLNPolylineFeature(coordinates: &coordinates, count: UInt(coordinates.count))
                    feature.attributes = ["color": RouteTint.mapHex(for: line.name, dark: darkMode)]
                    return feature
                }
                routeSource?.shape = features.isEmpty ? nil : MLNShapeCollectionFeature(shapes: features)
                var displayedWalks = model.planner.selected?.walks ?? []
                if let index = model.walkingMapIndex, displayedWalks.indices.contains(index) { displayedWalks = [displayedWalks[index]] }
                else if model.planner.started {
                    if case .walk(let index) = model.planner.currentStep { displayedWalks = [displayedWalks[index]] }
                    else { displayedWalks = [] }
                }
                // A cycling leg keeps its walking dots to the two ends; the ride is its own line.
                let visibleWalks: [[Coordinate]]
                if model.stationWalk.isActive { visibleWalks = [model.stationWalk.coordinates] }
                else if let index = model.activeWalkingIndex {
                    let leg = model.planner.selected?.walks.indices.contains(index) == true ? model.planner.selected?.walks[index] : nil
                    visibleWalks = leg?.bike != nil || leg?.drives == true ? leg!.footPaths : [model.planner.walkingCoordinates(at: index)]
                } else { visibleWalks = displayedWalks.flatMap(\.footPaths) }
                let walks = visibleWalks.filter { $0.count >= 2 }.map { walk -> MLNPolylineFeature in
                    var coordinates = walk.map(\.locationCoordinate)
                    return MLNPolylineFeature(coordinates: &coordinates, count: UInt(coordinates.count))
                }
                walkingSource?.shape = walks.isEmpty ? nil : MLNShapeCollectionFeature(shapes: walks)
                let rides = model.planner.bikeCoordinates.map { path -> MLNPolylineFeature in
                    var coordinates = path.map(\.locationCoordinate)
                    return MLNPolylineFeature(coordinates: &coordinates, count: UInt(coordinates.count))
                }
                cyclingSource?.shape = rides.isEmpty ? nil : MLNShapeCollectionFeature(shapes: rides)
                let drives = model.planner.carCoordinates.map { path -> MLNPolylineFeature in
                    var coordinates = path.map(\.locationCoordinate)
                    return MLNPolylineFeature(coordinates: &coordinates, count: UInt(coordinates.count))
                }
                drivingSource?.shape = drives.isEmpty ? nil : MLNShapeCollectionFeature(shapes: drives)
                (map.style?.layer(withIdentifier: "journey-driving-line") as? MLNLineStyleLayer)?.lineColor =
                    NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#E3E7ED" : "#3A414B"))
                (map.style?.layer(withIdentifier: "journey-driving-casing") as? MLNLineStyleLayer)?.lineColor =
                    NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#1C1F24" : "#FFFFFF"))
                (map.style?.layer(withIdentifier: "journey-cycling-line") as? MLNLineStyleLayer)?.lineColor =
                    NSExpression(forConstantValue: UIColor(liveHex: Self.bikeTint(.plenty, dark: darkMode)))
                updateTripStops()
                lastRouteKey = routeKey
            }
            buses.selectedID = model.selectedVehicleID
            buses.emphasizedIDs = model.selectedRouteID != nil && model.selectedVehicleID == nil && model.planner.selected == nil ? Set(model.routeVehicles().map(\.id)) : []
            buses.highlightSelected = model.highlightVehicle
            buses.reduceMotion = reduceMotion
            // Station dots remain tappable; their names must not cover the vehicle's anchored information.
            let hasVehicle = model.selectedVehicle != nil
            if lastStationBrowsing != model.stationBrowsing {
                let minimumZoom: Float = model.stationBrowsing ? 9.0 : 15.7
                map.style?.layer(withIdentifier: "nearby-station-dots")?.minimumZoomLevel = minimumZoom
                map.style?.layer(withIdentifier: "nearby-station-names")?.minimumZoomLevel = minimumZoom
                (map.style?.layer(withIdentifier: "nearby-station-dots") as? MLNSymbolStyleLayer)?.iconScale =
                    NSExpression(forConstantValue: model.stationBrowsing ? 1.0 : 0.85)
                lastStationBrowsing = model.stationBrowsing
            }
            let journeyFocus = model.planner.destination != nil || model.stationWalk.isActive
            map.style?.layer(withIdentifier:"nearby-station-dots")?.isVisible = !journeyFocus
            map.style?.layer(withIdentifier: "nearby-station-names")?.isVisible = !journeyFocus && (model.stationBrowsing || !hasVehicle)
            if lastJourneyStationFocus != journeyFocus {
                lastJourneyStationFocus = journeyFocus; updateNearbyStations(force:true)
            }
            let nextBuildingOpacity = model.highlightVehicle && hasVehicle ? 0.26 : 1.0
            if nextBuildingOpacity != buildingOpacityTarget || reduceMotion && buildingOpacity != nextBuildingOpacity {
                buildingOpacityTarget = nextBuildingOpacity
                buildingOpacity = buildingOpacityTarget
                buildingLayer?.fillExtrusionOpacityTransition = MLNTransition(duration: reduceMotion ? 0 : 0.25, delay: 0)
                buildingLayer?.fillExtrusionOpacity = NSExpression(forConstantValue: buildingOpacity)
            }
            if lastStationID != model.mapLabelStation?.id {
                let marker = point(model.mapLabelStation?.coordinate)
                marker?.attributes = ["icon": model.mapLabelStation?.mode == .bus ? "selected-station-marker" : model.mapLabelStation?.mode.isTrain == true ? "selected-rail-station-marker" : "selected-metro-station-marker"]
                stationSource?.shape = marker
                lastStationID = model.mapLabelStation?.id
                updateNearbyStations(force: true)
            }
            // A train's card is placed by its own layer: cleared here, it blinked away at every update, and a tap
            // on its button in that moment fell through to the map.
            if model.stationWalk.isActive || model.selectedVehicleID == nil && model.selectedTrainID == nil && model.mapLabelStation == nil { overlay.update(nil) }
            buses.setNeedsDisplay()
            updateStationAnchor()
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeWith reason: MLNCameraChangeReason, animated: Bool) {
            places.interacting = false
            places.request()
            updateNearbyStations()
            let center = Coordinate(latitude: mapView.centerCoordinate.latitude, longitude: mapView.centerCoordinate.longitude)
            DispatchQueue.main.async { [weak self] in self?.model.mapCenterChanged(center) }
            if model.cityFleetMode, model.selectedVehicleID == nil, model.selectedRouteID == nil, model.selectedStationID == nil,
               lastFocusRevision == model.focusRevision {
                cityCamera = savedCamera(mapView.camera)
            }
        }
        func mapViewDidFinishRenderingFrame(_ mapView: MLNMapView, fullyRendered: Bool) {
            places.dataReady = fullyRendered
            if fullyRendered { streetsArrived = true }
            places.request()
#if DEBUG
            MotionCostProbe.shared.noteMapFrame()
            zoomProbe.frame(zoom: mapView.zoomLevel, busEncode: buses?.lastEncodeMilliseconds ?? 0)
            zoomProbeFullyRendered = fullyRendered
#endif
            if !positionedInitialCamera, mapView.bounds.width > 0 {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.update(location: self.pendingLocation)
                }
            }
            updateStationAnchor()
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--test-transitions") { recordCameraSample(mapView) }
            recordPreviewCamera(mapView, fullyRendered: fullyRendered)
            recordTestCamera(mapView)
#endif
        }

#if DEBUG
        func mapViewDidFinishRenderingFrame(_ mapView: MLNMapView, fullyRendered: Bool,
            frameEncodingTime: Double, frameRenderingTime: Double) {
            zoomProbe.renderer(encoding: frameEncodingTime, rendering: frameRenderingTime)
            // MapLibre selects one delegate overload; preserve the normal frame callback.
            mapViewDidFinishRenderingFrame(mapView, fullyRendered: fullyRendered)
        }
#endif

        func point(_ coordinate: Coordinate?) -> MLNPointFeature? {
            guard let coordinate else { return nil }
            let feature = MLNPointFeature()
            feature.coordinate = coordinate.locationCoordinate
            return feature
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard model.isActive, let map else { return }
            if let sample = pacing.observe(timestamp: link.timestamp, targetInterval: link.targetTimestamp-link.timestamp) {
                UIDevice.current.isBatteryMonitoringEnabled = true
                JourneyDiagnostics.shared.record("display fps=\(Int(sample.framesPerSecond.rounded())) delayed=\(sample.delayedFrames)/\(sample.frames) longest_ms=\(Int(sample.longestGapMilliseconds.rounded())) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) battery_pct=\(Int(UIDevice.current.batteryLevel*100)) low_power=\(ProcessInfo.processInfo.isLowPowerModeEnabled) decor_still=\(MotionBudget.shared.conserving) \(DeviceProfile.summary)")
                MotionBudget.shared.notePacing(frames: sample.frames, delayed: sample.delayedFrames)
            }
#if DEBUG
            let tickStarted = CACurrentMediaTime()
            defer { zoomProbe.tick(milliseconds: (CACurrentMediaTime() - tickStarted) * 1000) }
            if zoomProbeMode == "light-tick" {
                recordTestCamera(map)
                buses?.setNeedsDisplay()
                return
            }
            if ProcessInfo.processInfo.arguments.contains("--test-transitions") { recordCameraSample(map) }
            recordTestCamera(map)
#endif
            let now = CACurrentMediaTime(), date = Date()
            let dt = lastTickTime > 0 ? min(0.1, max(0.001, now - lastTickTime)) : 1 / 60
            lastTickTime = now
            updateLocationMarker(map, elapsed: dt)
            guard let buses else { return }
            if now - lastPowerCheck > 1 {
                let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
                // Low Power Mode and a hot device fall back to 60 Hz; motion stays smooth either way.
                rateCap = lowPower ? 60 : fullFrameRate
#if DEBUG
                if zoomProbeMode == "60hz" { rateCap = 60 }
#endif
                lastPowerCheck = now
            }
            if buses.isAnimating(time: now, now: date) { buses.setNeedsDisplay() }
            if trains?.isAnimating(time: now, now: date) == true { trains?.setNeedsDisplay() }
            applyFrameRate(link, map, now: now, date: date)
            // Tile loading can delay a flight beyond its requested duration. Wait
            // for MapLibre's completion before following or avoiding buildings.
            guard !cameraMoving else { return }
            // Fingers on the map own the camera: following waits for them, and a moment more for the
            // zoom to coast to rest, instead of pulling against the gesture.
            if model.following || model.followingTrain || model.userMapMode != .free,
               map.gestureRecognizers?.contains(where: { $0.state == .began || $0.state == .changed }) == true {
                followSuspendedUntil = max(followSuspendedUntil, now + 0.3)
            }
            if now >= followSuspendedUntil { keepSelectedVehicleVisible(map, at: now) }
            guard !cameraMoving else { return }
            if model.userMapMode != .free, now >= followSuspendedUntil,
               let point = model.location.displayCoordinate, point.isInTaiwan {
                let camera = map.camera
                let center = Coordinate(latitude: camera.centerCoordinate.latitude, longitude: camera.centerCoordinate.longitude)
                let heading = model.userMapMode == .north ? 0 : model.location.currentHeading ?? camera.heading
                let delta = (heading - camera.heading + 540).truncatingRemainder(dividingBy: 360) - 180
                if center.distance(to: point) > 0.2 || abs(delta) > 0.15 {
                    let fraction = reduceMotion ? 1 : 1 - exp(-dt / 0.18)
                    camera.centerCoordinate = center.interpolate(to: point, fraction: fraction).locationCoordinate
                    camera.heading = (camera.heading + delta * fraction + 360).truncatingRemainder(dividingBy: 360)
                    map.setCamera(camera, animated: false)
                    fullRateUntil = now + 0.3
                }
            }
            if model.following, now >= followSuspendedUntil, let id = model.selectedVehicleID,
               !reduceMotion || now - lastFollowTime > 0.25,
               let pose = buses.pose(id: id, time: now, now: date), !pose.stale {
                let center = Coordinate(latitude: map.centerCoordinate.latitude, longitude: map.centerCoordinate.longitude)
                let aim = reduceMotion ? pose.coordinate : followAim(pose, at: now, dt: dt)
                if center.distance(to: aim) > (reduceMotion ? 0.5 : 0.015) {
                    let camera = map.camera
                    // Taking over from a flight or a pinch, the camera closes the gap gently and then holds on tightly.
                    let settle = 0.10 + 0.30 * exp(-(now - followEngagedAt) / 0.5)
                    let target = center.interpolate(to: aim, fraction: reduceMotion ? 1 : 1 - exp(-dt / settle))
                    camera.centerCoordinate = target.locationCoordinate
                    map.setCamera(camera, animated: false)
                    fullRateUntil = now + 0.3
                }
                lastFollowTime = now
            }
            if model.followingTrain, now >= followSuspendedUntil, let id = model.selectedTrainID,
               let train = trains?.trainInMotion(id: id, now: date) {
                map.setCamera(chaseCamera(map.camera, pose: train.pose, speed: train.speed, trainID: id, at: date, dt: dt), animated: false)
            }
        }

        /// Where the camera looks while following a bus: a little ahead of it, so more of the road to come
        /// is in view than the road behind. The lead grows with the bus's speed (none while it stands at a
        /// stop or a light) and swings round gradually, so a turn sweeps instead of snapping.
        var followEngagedAt: CFTimeInterval = 0
        var followLeadID = ""
        var followLeadEast = 0.0, followLeadNorth = 0.0
        var followSpeed = 0.0
        var followLastPoint: Coordinate?

        /// A chase camera for a followed train: it settles behind the train and turns with the
        /// track, looking a little ahead while moving. At a platform it lifts and drifts slowly
        /// around the station, then swings back behind as the train leaves. Every change is eased,
        /// and Reduce Motion keeps the plain centred follow.
        var chaseHeading: Double?
        var chaseOrbit = 0.0
        /// How much closer or farther than its own framing the rider pinched the chase camera.
        var chaseScale = 1.0
        var chasePinched = false
        /// How far to one side of the train the rider turned the chase camera.
        var chaseTurn = 0.0

        private func updateLocationMarker(_ map: MLNMapView, elapsed: Double) {
            locationMotion.update(coordinate: model.location.displayCoordinate, heading: model.location.currentHeading,
                                  elapsed: elapsed, reduceMotion: reduceMotion)
            guard let point = locationMotion.coordinate else { locationMarker.isHidden = true; overlay.userPoint = nil; return }
            let screen = map.convert(point.locationCoordinate, toPointTo: map)
            guard screen.x.isFinite, screen.y.isFinite else { locationMarker.isHidden = true; return }
            locationMarker.isHidden = !map.bounds.insetBy(dx: -48, dy: -48).contains(screen)
            locationMarker.center = screen
            overlay.userPoint = locationMarker.isHidden ? nil : map.convert(screen, to: nil)
            var angle: Double?
            if let bearing = locationMotion.heading {
                let radians = bearing * .pi / 180
                let ahead = Coordinate(latitude: point.latitude + cos(radians) * 30 / 111_320,
                                       longitude: point.longitude + sin(radians) * 30 / (111_320 * cos(point.latitude * .pi / 180)))
                let target = map.convert(ahead.locationCoordinate, toPointTo: map)
                angle = atan2(Double(target.x - screen.x), Double(screen.y - target.y))
            }
            locationMarker.update(direction: angle, accuracy: model.location.headingAccuracy ?? 20)
            // A marker gliding to a new fix or turning keeps the full rate for a moment.
            if !locationMarker.isHidden,
               abs(screen.x - lastMarkerPoint.x) > 0.25 || abs(screen.y - lastMarkerPoint.y) > 0.25 || abs((angle ?? 0) - lastMarkerAngle) > 0.01 {
                fullRateUntil = max(fullRateUntil, CACurrentMediaTime() + 0.3)
            }
            lastMarkerPoint = screen; lastMarkerAngle = angle ?? 0
        }
        private var lastMarkerPoint = CGPoint.zero
        private var lastMarkerAngle = 0.0

        /// Every frame of a gesture, a deceleration or an animated camera change keeps the full rate.
        func mapView(_ mapView: MLNMapView, regionIsChangingWith reason: MLNCameraChangeReason) {
            fullRateUntil = max(fullRateUntil, CACurrentMediaTime() + 0.3)
        }
        func mapView(_ mapView: MLNMapView, regionWillChangeWith reason: MLNCameraChangeReason, animated: Bool) {
            raiseFrameRate()
            let gestures: MLNCameraChangeReason = [.gesturePan, .gesturePinch, .gestureRotate, .gestureTilt, .gestureZoomIn, .gestureZoomOut, .gestureOneFingerZoom, .resetNorth]
            if !reason.intersection(gestures).isEmpty {
                places.interacting = true
                places.suspend()
                lastFocusWasLeavingCity = false
                cameraMoveToken += 1; cameraMoving = false
                places.flying = false
                // Zooming, tilting or turning the map is a closer look at what is being followed, as in
                // Apple Maps; only dragging the map away lets go of it. Following pauses while the fingers
                // are down (see `tick`) and picks the bus or the rider up again afterwards.
                // Two fingers never move apart without also sliding or turning a little; that is still a zoom.
                let fingers = mapView.gestureRecognizers?.compactMap { ($0 as? UIPanGestureRecognizer)?.numberOfTouches }.max() ?? 0
                let pinching = reason.contains(.gesturePinch) || fingers >= 2
                let dragged = reason.contains(.resetNorth) || reason.contains(.gesturePan) && !pinching
                let turned = reason.contains(.gestureRotate)
#if DEBUG
                TouchLog.note("map told reason=\(reason.rawValue) dragged=\(dragged)")
#endif
                let keepsBus = model.following && model.selectedVehicleID != nil && !model.followingTrain
                let keepsRider = model.userMapMode != .free && !turned
                // The train's chase camera tilts by itself; the distance and the side are the rider's to keep.
                let keepsTrain = model.followingTrain && model.selectedTrainID != nil && !reason.contains(.gestureTilt)
                if !dragged, keepsBus || keepsRider || keepsTrain {
                    if keepsTrain { chasePinched = true }
                    followSuspendedUntil = max(followSuspendedUntil, CACurrentMediaTime() + 0.35)
                    DispatchQueue.main.async { [weak self] in
                        if let self, let map = self.map { self.applyPendingInset(map) }
                    }
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    self?.model.mapWasMoved = true
                    self?.model.following = false
                    self?.model.followingTrain = false
                    self?.model.stopUserTracking()
                    if let self, let map = self.map { self.applyPendingInset(map) }
                }
            }
        }

        func mapViewDidFailLoadingMap(_ mapView: MLNMapView, withError error: Error) {
            DispatchQueue.main.async { [weak self] in self?.model.mapError = "底圖載入失敗，仍可查站牌與到站資訊" }
        }

        var lastTappedPlace: MapPlaceSelection?
        var lastTappedDark = false
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
    }
}

/// A device dot is circular; every bus stop uses a bus symbol. This view does not intercept map gestures.
final class DeviceLocationMarker: UIView {
    private let fan = CALayer()
    private var bands: [CAShapeLayer] = []
    private var lastAccuracy = -1.0
    private(set) var headingVisible = false
    private(set) var directionAngle = 0.0

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 96, height: 96))
        isUserInteractionEnabled = false; isAccessibilityElement = false; isHidden = true
        backgroundColor = .clear
        fan.frame = bounds; layer.addSublayer(fan)
        for opacity in [0.05, 0.08, 0.12] {
            let band = CAShapeLayer(); band.frame = bounds
            band.fillColor = UIColor.systemBlue.withAlphaComponent(opacity).cgColor
            fan.addSublayer(band); bands.append(band)
        }
        let halo = CAShapeLayer()
        halo.path = UIBezierPath(ovalIn: CGRect(x: 34, y: 34, width: 28, height: 28)).cgPath
        halo.fillColor = UIColor.systemBlue.withAlphaComponent(0.1).cgColor; layer.addSublayer(halo)
        let dot = CAShapeLayer()
        dot.path = UIBezierPath(ovalIn: CGRect(x: 41, y: 41, width: 14, height: 14)).cgPath
        dot.fillColor = UIColor.systemBlue.cgColor; dot.strokeColor = UIColor.white.cgColor; dot.lineWidth = 3
        dot.shadowColor = UIColor.black.cgColor; dot.shadowOpacity = 0.18; dot.shadowRadius = 3; dot.shadowOffset = CGSize(width: 0, height: 1)
        layer.addSublayer(dot)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func update(direction: Double?, accuracy: Double) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        headingVisible = direction != nil; fan.isHidden = !headingVisible
        if let direction { directionAngle = direction; fan.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(direction))) }
        if abs(accuracy - lastAccuracy) > 1 {
            let halfAngle = CGFloat(min(48, max(25, accuracy + 20))) * .pi / 180
            for (index, band) in bands.enumerated() {
                let path = UIBezierPath(); path.move(to: CGPoint(x: 48, y: 48))
                path.addArc(withCenter: CGPoint(x: 48, y: 48), radius: CGFloat(46 - index * 11),
                            startAngle: -.pi / 2 - halfAngle, endAngle: -.pi / 2 + halfAngle, clockwise: true)
                path.close(); band.path = path.cgPath
            }
            lastAccuracy = accuracy
        }
        CATransaction.commit()
    }
}

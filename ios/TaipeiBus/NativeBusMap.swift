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
        private weak var map: MLNMapView?
        private var buses: NativeBusLayer?
        private var trains: NativeBusLayer?
        private var metroSource: MLNShapeSource?
        private var metroStationsSource: MLNShapeSource?
        private var metroExitsSource: MLNShapeSource?
        private var railSource: MLNShapeSource?
        private var railStationsSource: MLNShapeSource?
        private var lastRailKey = ""
        private var lastMetroKey = ""
        private var lastMetroTrainKey = ""
        private var lastMetroFocusKey = ""
        private var metroFocusKey: String {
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
        private var metroFocusLines: Set<String> { model.metadata.metro.sharingTrack(metroChosenLines) }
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
        private let places = ViewportPlaceRenderer()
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
        private var lastFocusRevision = -1
        private var lastFollowTime: CFTimeInterval = 0
        private var lastTickTime: CFTimeInterval = 0
        private var followSuspendedUntil: CFTimeInterval = 0
        private var cameraMoving = false
        private var cameraMoveToken = 0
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
        private var lastNearbyUpdate: CFTimeInterval = 0
        private var lastNearbyCenter: Coordinate?
        private var lastStationSearchKey = ""
        private var lastStationBrowsing: Bool?
        private var lastJourneyStationFocus: Bool?
        private var buildingOpacity = 1.0
        private var buildingOpacityTarget = 1.0
        private var buildingLayer: MLNFillExtrusionStyleLayer?
        private var lastStationID: String?
        private var pendingLocation: Coordinate?
        private var routeSource: MLNShapeSource?
        private var walkingSource: MLNShapeSource?
        private var tripStopsSource: MLNShapeSource?
        private var stationSource: MLNShapeSource?
        private let locationMarker = DeviceLocationMarker()
        private var locationMotion = DeviceLocationMotion()
        private var nearbySource: MLNShapeSource?
        private var bikeSource: MLNShapeSource?
        private var cyclingSource: MLNShapeSource?
        private var drivingSource: MLNShapeSource?
        private var lastBikeKey = ""
        private let overlay: MapSelectionOverlay
        private var lastMetadataCount = -1
        private var cityCamera: MLNMapCamera?
        private var beforeCityCamera: MLNMapCamera?
        private var lastCameraTarget: MLNMapCamera?
        private var lastCameraTargetRevision = -1
        private var lastFocusWasLeavingCity = false
        private var insetWork: DispatchWorkItem?
        private var pendingInset: UIEdgeInsets?
        private var refitEasesOut = false
        private var lastVisibilityCheck: CFTimeInterval = 0
        private var lastVisibilityTarget: Coordinate?
        private var visibilityVehicleID: String?
        private var visibilityAdjustments = 0
        private var consecutiveVisibilityAdjustments = 0
        private var lastVisibilityAdjustmentAt: CFTimeInterval = 0
#if DEBUG
        private var lastTestCameraAt: CFTimeInterval = 0
        private let zoomProbe = ZoomPerformanceProbe()
        private var zoomProbeObserver: NSObjectProtocol?
        private var zoomProbeVisibility: [String: Bool] = [:]
        private var zoomProbeCamera: MLNMapCamera?
        private var zoomProbeMode = "baseline"
        private var zoomProbeStyle = "bounded"
        private var zoomProbeStyleReady = true
        private var zoomProbeFullyRendered = false
        private struct CameraTransitionTrace {
            let started: CFTimeInterval
            let revision: Int
            var duration: Double
            var targetZoom: Double
            var samples: [[String: Double]] = []
        }
        private var cameraTransitions: [CameraTransitionTrace] = []
#endif
        private var positionedInitialCamera = false
        private var lastAppearance: LiveSettings.Appearance?
        private var lastDarkMode: Bool?
        private var lastLanguage: AppLanguage?
        private var dayPaints: [String: [String: NSExpression]] = [:]
#if DEBUG
        private var lastPreviewCameraSignature = ""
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
            tripNames.predicate = NSPredicate(format: "waypoint == 0 AND minor == 0")
            localNames.predicate = NSPredicate(format: "waypoint == 0 AND minor == 1"); localNames.minimumZoomLevel = 10.5
            for names in [tripNames, localNames] {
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
            style.addLayer(localNames); style.addLayer(tripNames); style.addLayer(entranceSigns)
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

        /// YouBike docks: a small coloured dot per station at street zoom, with the number of
        /// bikes standing there once the camera is close enough to read it.
        private func installBikes(_ style: MLNStyle) {
            let source = MLNShapeSource(identifier: "bike-stations", shape: nil, options: nil)
            style.addSource(source); bikeSource = source
            let dots = MLNCircleStyleLayer(identifier: "bike-station-dots", source: source)
            dots.minimumZoomLevel = 14.5
            dots.circleRadius = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 14.5, 3.0, 17, 6.2, 19, 8.5])
            dots.circleColor = NSExpression(mglJSONObject: ["to-color", ["get", "tint"]])
            dots.circleStrokeColor = NSExpression(forConstantValue: UIColor.white)
            dots.circleStrokeWidth = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 14.5, 0.9, 17, 1.8])
            dots.circlePitchAlignment = NSExpression(forConstantValue: "map")
            // On the street, so under the buses and under a train on the viaduct above it.
            if let vehicles = style.layer(withIdentifier: "native-buses") { style.insertLayer(dots, below: vehicles) } else { style.addLayer(dots) }
            let counts = MLNSymbolStyleLayer(identifier: "bike-station-counts", source: source)
            counts.minimumZoomLevel = 16.5
            counts.text = NSExpression(forKeyPath: "label")
            counts.textFontNames = NSExpression(forConstantValue: ["Noto Sans Bold", "Noto Sans Regular"])
            counts.textFontSize = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 16.5, 9.5, 19, 12])
            counts.textHaloWidth = NSExpression(forConstantValue: 1.6)
            counts.textTranslation = NSExpression(forConstantValue: NSValue(cgVector: CGVector(dx: 0, dy: -13)))
            style.addLayer(counts)
        }
        /// Apple Maps keeps availability readable at a glance: green is stocked, amber is
        /// nearly empty, red has nothing to rent, grey means the app has no current count.
        static func bikeTint(_ supply: BikeSupply, dark: Bool) -> String {
            switch supply {
            case .plenty: return dark ? "#30D158" : "#1E7F3C"
            case .few: return dark ? "#FF9F0A" : "#B35900"
            case .empty: return dark ? "#FF453A" : "#D70015"
            case .suspended, .unknown: return dark ? "#8E8E93" : "#8A8A8E"
            }
        }
        private func updateBikes(map: MLNMapView) {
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

        private func addStationLayer(id: String, style: MLNStyle) -> MLNShapeSource {
            let source = MLNShapeSource(identifier: id, shape: nil, options: nil)
            style.addSource(source)
            let layer = MLNSymbolStyleLayer(identifier: "\(id)-dot", source: source)
            layer.iconImageName = NSExpression(mglJSONObject: ["coalesce", ["get", "icon"], "selected-station-marker"])
            layer.iconAllowsOverlap = NSExpression(forConstantValue: true)
            style.addLayer(layer)
            return source
        }

        private var markerBlue: UIColor { UIColor(liveHex: darkMode ? MapChrome.walkingDark : RouteTint.general) }

        /// Every line keeps its own colour whether it runs in a tunnel, at grade or on a viaduct.
        /// Only at close street zoom does a viaduct's ground line step back, because the 3D deck
        /// above it carries the same colour and a second copy offset by the camera tilt reads as clutter.
        static func metroLineOpacity(dimmed: Bool, casing: Bool) -> NSExpression {
            let f = (dimmed ? (casing ? 0.18 : 0.14) : 1.0)
            func level(_ elevated: Double) -> [Any] {
                ["*", ["case", ["get", "focus"], f, f * (casing ? 0.1 : 0.22)],
                 ["match", ["get", "structure"], "elevated", elevated, 1]]
            }
            return NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 15.5, level(1), 16.5, level(casing ? 0 : 0.25)])
        }

        /// The metro is drawn as part of the map itself, like Apple Maps' transit lines: full
        /// line colours on the ground beneath buildings and labels, widening with zoom.
        private func installMetro(_ style: MLNStyle) {
            // The base map's grey OSM metro tracks would double every coloured line.
            for id in ["tunnel_transit_rail", "tunnel_transit_rail_hatching", "road_transit_rail",
                       "road_transit_rail_hatching", "bridge_transit_rail", "bridge_transit_rail_hatching"] {
                style.layer(withIdentifier: id)?.isVisible = false
            }
            func zoomed(_ stops: [Double: Double]) -> NSExpression {
                let head: [Any] = ["interpolate", ["exponential", 1.5], ["zoom"]]
                let tail: [Any] = stops.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] as [Any] }
                return NSExpression(mglJSONObject: head + tail)
            }
            let source = MLNShapeSource(identifier: "metro-network", shape: nil, options: nil)
            style.addSource(source); metroSource = source
            let casing = MLNLineStyleLayer(identifier: "metro-network-casing", source: source)
            casing.lineColor = NSExpression(forConstantValue: UIColor.white)
            casing.lineWidth = zoomed([9: 2.6, 12: 4.8, 14: 6.8, 16: 8.6, 18: 11])
            casing.lineJoin = NSExpression(forConstantValue: "round"); casing.lineCap = NSExpression(forConstantValue: "round")
            let lines = MLNLineStyleLayer(identifier: "metro-network-lines", source: source)
            lines.lineColor = NSExpression(mglJSONObject: ["to-color", ["get", "color"]])
            lines.lineWidth = zoomed([9: 1.4, 12: 2.8, 14: 4.2, 16: 5.6, 18: 7.5])
            lines.lineJoin = NSExpression(forConstantValue: "round"); lines.lineCap = NSExpression(forConstantValue: "round")
            casing.lineOpacity = Self.metroLineOpacity(dimmed: false, casing: true)
            lines.lineOpacity = Self.metroLineOpacity(dimmed: false, casing: false)
            // Ground level: above streets, under 3D buildings and every label.
            if let below = style.layer(withIdentifier: "building") {
                style.insertLayer(casing, below: below); style.insertLayer(lines, below: below)
            } else { style.addLayer(casing); style.addLayer(lines) }
            installRail(style, below: casing)
            let stations = MLNShapeSource(identifier: "metro-stations", shape: nil, options: nil)
            style.addSource(stations); metroStationsSource = stations
            let dots = MLNCircleStyleLayer(identifier: "metro-station-dots", source: stations)
            dots.minimumZoomLevel = 11.5
            // Interchanges read as larger white stops with a dark rim, like the official map.
            dots.circleRadius = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"],
                11.5, ["case", ["get", "transfer"], 3.4, 2.2], 14, ["case", ["get", "transfer"], 5.6, 3.8],
                17, ["case", ["get", "transfer"], 8, 5.6]])
            dots.circleColor = NSExpression(forConstantValue: UIColor.white)
            dots.circleStrokeColor = NSExpression(mglJSONObject: ["to-color", ["get", "rim"]])
            dots.circleStrokeWidth = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 11.5, 1.2, 15, 2.2])
            dots.circlePitchAlignment = NSExpression(forConstantValue: "map")
            style.addLayer(dots)
            let names = MLNSymbolStyleLayer(identifier: "metro-station-names", source: stations)
            names.minimumZoomLevel = 12.5
            names.text = NSExpression(forKeyPath: "name")
            names.textFontNames = NSExpression(forConstantValue: ["Noto Sans Bold", "Noto Sans Regular"])
            names.textFontSize = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 12.5, 10.5, 16, 13])
            names.textHaloWidth = NSExpression(forConstantValue: 1.6)
            names.textVariableAnchor = NSExpression(forConstantValue: ["top", "bottom", "left", "right"])
            names.textRadialOffset = NSExpression(forConstantValue: 0.95)
            names.symbolSortKey = NSExpression(mglJSONObject: ["case", ["get", "transfer"], 0, 1])
            // Interchanges stay labelled first; ordinary stations appear as room allows.
            style.addLayer(names)
            let exits = MLNShapeSource(identifier: "metro-exits", shape: nil, options: nil)
            style.addSource(exits); metroExitsSource = exits
            let labels = MLNSymbolStyleLayer(identifier: "metro-exit-labels", source: exits)
            labels.minimumZoomLevel = 16; labels.iconImageName = NSExpression(forKeyPath: "icon")
            labels.iconPadding = NSExpression(forConstantValue: 3)
            style.addLayer(labels)
        }
        /// 台鐵 and 高鐵 under the metro: the railway's own striped line, and the high-speed line in orange.
        private func installRail(_ style: MLNStyle, below: MLNStyleLayer) {
            let source = MLNShapeSource(identifier: "rail-network", shape: nil, options: nil)
            style.addSource(source); railSource = source
            func width(_ values: [Double]) -> NSExpression {
                NSExpression(mglJSONObject: ["interpolate", ["exponential", 1.5], ["zoom"], 6, values[0], 9, values[1], 12, values[2], 15, values[3], 18, values[4]])
            }
            let lines = MLNLineStyleLayer(identifier: "rail-network-lines", source: source)
            lines.lineColor = NSExpression(mglJSONObject: ["to-color", ["get", "color"]])
            lines.lineWidth = width([1.1, 1.7, 2.6, 4, 6.5]); lines.lineJoin = NSExpression(forConstantValue: "round")
            let ties = MLNLineStyleLayer(identifier: "rail-network-ties", source: source)
            ties.predicate = NSPredicate(format: "fast == NO"); ties.minimumZoomLevel = 9
            ties.lineColor = NSExpression(forConstantValue: UIColor.white)
            ties.lineWidth = width([0.5, 0.8, 1.4, 2.4, 4.3]); ties.lineDashPattern = NSExpression(forConstantValue: [4, 4])
            style.insertLayer(lines, below: below); style.insertLayer(ties, below: below)
            let stations = MLNShapeSource(identifier: "rail-stations", shape: nil, options: nil)
            style.addSource(stations); railStationsSource = stations
            // The stations most trains call at come first; the small ones appear with the towns around them.
            for (suffix, condition, dotZoom, nameZoom) in [("major", "major == YES", 7.5, 8.5), ("minor", "major == NO", 10.5, 11.5)] {
                let dots = MLNCircleStyleLayer(identifier: "rail-station-dots-" + suffix, source: stations)
                dots.predicate = NSPredicate(format: condition); dots.minimumZoomLevel = Float(dotZoom)
                dots.circleRadius = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 7.5, 2.2, 12, 3.6, 17, 7])
                dots.circleColor = NSExpression(forConstantValue: UIColor.white)
                dots.circleStrokeColor = NSExpression(mglJSONObject: ["to-color", ["get", "color"]])
                dots.circleStrokeWidth = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 7.5, 1.2, 15, 2.4])
                dots.circlePitchAlignment = NSExpression(forConstantValue: "map")
                style.addLayer(dots)
                let names = MLNSymbolStyleLayer(identifier: "rail-station-names-" + suffix, source: stations)
                names.predicate = NSPredicate(format: condition); names.minimumZoomLevel = Float(nameZoom)
                names.text = NSExpression(forKeyPath: "name")
                names.textFontNames = NSExpression(forConstantValue: ["Noto Sans Bold", "Noto Sans Regular"])
                names.textFontSize = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 8.5, 11, 16, 13.5])
                names.textHaloWidth = NSExpression(forConstantValue: 1.6)
                names.textVariableAnchor = NSExpression(forConstantValue: ["top", "bottom", "left", "right"])
                names.textRadialOffset = NSExpression(forConstantValue: 0.95)
                style.addLayer(names)
            }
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
        private func updateMetro(map: MLNMapView) {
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

        private var lastScheduleKey = ""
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

        /// Street-level stop: a white disc with a blue rim and bus glyph, like Apple Maps transit stops.
        private func stationIcon(size: CGFloat, symbol: String = "bus.fill") -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: size + 6, height: size + 6)).image { context in
                let rect = CGRect(x: 3, y: 3, width: size, height: size)
                context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 2.5, color: UIColor.black.withAlphaComponent(0.25).cgColor)
                let disc = UIBezierPath(ovalIn: rect)
                UIColor(liveHex: darkMode ? "#2C2C2E" : "#FFFFFF").setFill(); disc.fill()
                context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
                markerBlue.setStroke(); disc.lineWidth = max(1.5, size * 0.09); disc.stroke()
                let glyph = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: size * 0.48, weight: .semibold))?
                    .withTintColor(markerBlue, renderingMode: .alwaysOriginal)
                glyph?.draw(in: rect.insetBy(dx: size * 0.25, dy: size * 0.25))
            }
        }

        /// A teardrop pin whose tip sits at the image centre, so every symbol layer
        /// can keep its default centre anchor and existing hit testing.
        /// `label` draws a number instead of a symbol: the stops of a trip with several stops.
        private func pinIcon(symbol: String, color: UIColor, width: CGFloat = 30, label: String? = nil) -> UIImage {
            let height = width * 1.3
            return UIGraphicsImageRenderer(size: CGSize(width: width + 6, height: height * 2)).image { context in
                let tip = CGPoint(x: 3 + width / 2, y: height)
                let radius = width / 2
                let center = CGPoint(x: tip.x, y: tip.y - height + radius + 1)
                let path = UIBezierPath()
                path.move(to: tip)
                path.addCurve(to: CGPoint(x: center.x - radius, y: center.y), controlPoint1: CGPoint(x: tip.x - radius * 0.35, y: tip.y - radius * 0.45),
                              controlPoint2: CGPoint(x: center.x - radius, y: center.y + radius * 0.75))
                path.addArc(withCenter: center, radius: radius, startAngle: .pi, endAngle: 0, clockwise: true)
                path.addCurve(to: tip, controlPoint1: CGPoint(x: center.x + radius, y: center.y + radius * 0.75),
                              controlPoint2: CGPoint(x: tip.x + radius * 0.35, y: tip.y - radius * 0.45))
                path.close()
                context.cgContext.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3, color: UIColor.black.withAlphaComponent(0.3).cgColor)
                color.setFill(); path.fill()
                context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
                UIColor.white.setStroke(); path.lineWidth = 1.5; path.stroke()
                let glyphSize = radius * 1.05
                if let label {
                    let text = NSAttributedString(string: label, attributes: [
                        .font: UIFont.systemFont(ofSize: radius * 1.15, weight: .heavy), .foregroundColor: UIColor.white])
                    let size = text.size()
                    text.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
                    return
                }
                UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: glyphSize, weight: .bold))?
                    .withTintColor(.white, renderingMode: .alwaysOriginal)
                    .draw(in: CGRect(x: center.x - glyphSize / 2, y: center.y - glyphSize / 2, width: glyphSize, height: glyphSize))
            }
        }

        private func journeyStopIcon(color: UIColor? = nil) -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 14, height: 14)).image { _ in
                let circle = UIBezierPath(ovalIn: CGRect(x: 2.5, y: 2.5, width: 9, height: 9))
                UIColor(liveHex: darkMode ? "#2C2C2E" : "#FFFFFF").setFill(); circle.fill()
                (color ?? markerBlue).setStroke(); circle.lineWidth = 2.2; circle.stroke()
            }
        }
        /// Stop markers take the colour of the route that serves them, like its line.
        private var tintedTripIcons: Set<String> = []
        private func tripIcon(_ kind: String, route: String) -> String {
            let hex = RouteTint.mapHex(for: route, dark: darkMode)
            let name = "journey-\(kind)-\(hex)"
            guard !tintedTripIcons.contains(name), let style = map?.style else { return name }
            let color = UIColor(liveHex: hex)
            let image = kind == "waypoint" ? journeyStopIcon(color: color)
                : journeyEndpointIcon(symbol: kind == "alighting" ? "arrow.down" : RouteTint.train(route) != nil ? "train.side.front.car" : model.metadata.metro.lines.first(where: { $0.name == route }).map { $0.mode == .ferry ? "ferry.fill" : "tram.fill" } ?? "bus.fill", color: color)
            style.setImage(image, forName: name); tintedTripIcons.insert(name)
            return name
        }

        /// The yellow exit plate of `ExitSign`, larger and with the walking person where a route uses the exit.
        private func exitSign(_ number: String?, entering: Bool? = nil) -> String {
            let text = number ?? ExitSign.unnumbered
            let name = "exit-sign-\(text)" + (entering.map { $0 ? "-in" : "-out" } ?? "")
            guard !tintedTripIcons.contains(name), let style = map?.style else { return name }
            let rounded = UIFont.systemFont(ofSize: entering == nil ? 11 : 14, weight: .bold)
            let font = rounded.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: rounded.pointSize) } ?? rounded
            let label = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor(liveHex: ExitSign.ink)])
            let person = entering.flatMap {
                UIImage(systemName: ExitSign.symbol(entering: $0), withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold))?
                    .withTintColor(UIColor(liveHex: ExitSign.ink), renderingMode: .alwaysOriginal)
            }
            let words = label.size(), height: CGFloat = entering == nil ? 17 : 23
            let content = words.width + (person.map { $0.size.width + 3 } ?? 0)
            let plate = CGRect(x: 3, y: 3, width: max(height, ceil(content) + 10), height: height)
            style.setImage(UIGraphicsImageRenderer(size: CGSize(width: plate.width + 6, height: height + 6)).image { context in
                let path = UIBezierPath(roundedRect: plate, cornerRadius: entering == nil ? 4.5 : 6)
                context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 2, color: UIColor.black.withAlphaComponent(0.28).cgColor)
                UIColor(liveHex: ExitSign.yellow).setFill(); path.fill()
                context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
                UIColor.white.setStroke(); path.lineWidth = 1.5; path.stroke()
                var x = plate.midX - content / 2
                if let person {
                    person.draw(at: CGPoint(x: x, y: plate.midY - person.size.height / 2)); x += person.size.width + 3
                }
                label.draw(at: CGPoint(x: x, y: plate.midY - words.height / 2))
            }, forName: name)
            tintedTripIcons.insert(name)
            return name
        }

        private func journeyEndpointIcon(symbol: String, color: UIColor) -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 30, height: 30)).image { context in
                let circle = UIBezierPath(ovalIn: CGRect(x: 4, y: 4, width: 22, height: 22))
                context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 2.5, color: UIColor.black.withAlphaComponent(0.28).cgColor)
                color.setFill(); circle.fill()
                context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
                UIColor.white.setStroke(); circle.lineWidth = 2; circle.stroke()
                UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold))?
                    .withTintColor(.white, renderingMode: .alwaysOriginal).draw(in: CGRect(x: 9.5, y: 9.5, width: 11, height: 11))
            }
        }

        /// Direction marks drawn along the selected line; the image points along +x.
        private func routeChevron() -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12)).image { _ in
                let path = UIBezierPath()
                path.move(to: CGPoint(x: 4, y: 2.5)); path.addLine(to: CGPoint(x: 8.5, y: 6)); path.addLine(to: CGPoint(x: 4, y: 9.5))
                UIColor.white.setStroke(); path.lineWidth = 2; path.lineCapStyle = .round; path.lineJoinStyle = .round; path.stroke()
            }
        }

        /// Point-of-interest categories, coloured like Apple Maps. Keep in sync with taipei.json.
        static let poiCategories: [(name: String, symbol: String, hex: String, darkHex: String, classes: [String])] = [
            ("poi-food", "fork.knife", "#E8730C", "#FF9F45", ["restaurant", "fast_food", "bar", "beer", "bakery", "ice_cream"]),
            ("poi-cafe", "cup.and.saucer.fill", "#E8730C", "#FF9F45", ["cafe"]),
            ("poi-shop", "bag.fill", "#C99700", "#F2C94C", ["shop", "clothing_store", "alcohol_shop", "butcher", "jewelry", "books", "mobile_phone", "music"]),
            ("poi-grocery", "cart.fill", "#C99700", "#F2C94C", ["grocery"]),
            ("poi-health", "cross.fill", "#E0405E", "#FF7A93", ["hospital", "pharmacy", "dentist", "doctors", "veterinary"]),
            ("poi-education", "graduationcap.fill", "#9A6B3F", "#D4A373", ["school", "college", "library", "kindergarten"]),
            ("poi-park", "leaf.fill", "#3E9B4F", "#6FCF7F", ["park", "garden", "playground", "zoo"]),
            ("poi-culture", "star.fill", "#C2479C", "#E889CB", ["museum", "art_gallery", "attraction", "monument", "castle", "theatre", "cinema"]),
            ("poi-lodging", "bed.double.fill", "#7B61D9", "#A99BFF", ["lodging"]),
            ("poi-service", "building.columns.fill", "#6E7C91", "#A7B3C6", ["bank", "post", "town_hall", "police", "fire_station"]),
            ("poi-worship", "building.fill", "#8A8A8E", "#B8B8BD", ["place_of_worship"]),
            ("poi-rail", "tram.fill", "#2F7BE5", "#6EA8FF", ["railway"]),
        ]
        /// Category colours lifted for the dark map, matched on the place class.
        static let poiDarkTextColor: NSExpression = {
            var match: [Any] = ["match", ["get", "class"]]
            for category in poiCategories { match.append(category.classes); match.append(category.darkHex) }
            match.append("#C7C9CF")
            return NSExpression(mglJSONObject: ["to-color", match])
        }()
        private func poiIcon(symbol: String, color: UIColor) -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in
                let disc = UIBezierPath(ovalIn: CGRect(x: 1.5, y: 1.5, width: 21, height: 21))
                color.setFill(); disc.fill()
                UIColor.white.setStroke(); disc.lineWidth = 1.5; disc.stroke()
                let configuration = UIImage.SymbolConfiguration(pointSize: 10.5, weight: .bold)
                if let glyph = UIImage(systemName: symbol, withConfiguration: configuration)?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                    glyph.draw(in: CGRect(x: 12 - glyph.size.width / 2, y: 12 - glyph.size.height / 2, width: glyph.size.width, height: glyph.size.height))
                }
            }
        }
        private func installMarkerImages(_ style: MLNStyle) {
            tintedTripIcons = []
            for category in Self.poiCategories {
                style.setImage(poiIcon(symbol: category.symbol, color: UIColor(liveHex: darkMode ? category.darkHex : category.hex)), forName: category.name)
            }
            style.setImage(stationIcon(size: 22), forName: "station-marker")
            style.setImage(stationIcon(size: 22, symbol: "tram.fill"), forName: "metro-station-marker")
            style.setImage(stationIcon(size: 22, symbol: "ferry.fill"), forName: "pier-station-marker")
            style.setImage(stationIcon(size: 22, symbol: "train.side.front.car"), forName: "rail-station-marker")
            style.setImage(pinIcon(symbol: "train.side.front.car", color: markerBlue), forName: "selected-rail-station-marker")
            style.setImage(pinIcon(symbol: "bus.fill", color: markerBlue), forName: "selected-station-marker")
            style.setImage(pinIcon(symbol: "tram.fill", color: markerBlue), forName: "selected-metro-station-marker")
            style.setImage(pinIcon(symbol: "flag.fill", color: UIColor(liveHex: darkMode ? "#FF6961" : "#D93636"), width: 26), forName: "destination-marker")
            style.setImage(journeyStopIcon(), forName: "journey-waypoint")
            style.setImage(journeyEndpointIcon(symbol: "bus.fill", color: markerBlue), forName: "journey-boarding")
            style.setImage(journeyEndpointIcon(symbol: "arrow.down", color: markerBlue), forName: "journey-alighting")
            style.setImage(journeyEndpointIcon(symbol: "figure.walk", color: markerBlue), forName: "journey-entrance")
            style.setImage(pinIcon(symbol: "flag.fill", color: UIColor(liveHex: darkMode ? "#FF6961" : "#D93636"), width: 26), forName: "journey-destination")
        }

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

        private func applyPendingInset(_ map: MLNMapView) {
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

        private func updateTripStops() {
            if let station = model.stationWalk.target {
                let feature = MLNPointFeature(); feature.coordinate = station.coordinate.locationCoordinate
                feature.attributes = ["name": station.bilingualName, "stationID": station.id, "icon": "destination-marker", "waypoint": 0, "minor": 0]
                tripStopsSource?.shape = MLNShapeCollectionFeature(shapes: [feature]); return
            }
            guard let option = model.planner.selected else { tripStopsSource?.shape = nil; return }
            var features: [String: MLNPointFeature] = [:]
            func add(_ coordinate: Coordinate, id: String, title: String, waypoint: Bool = false) {
                let feature = MLNPointFeature(); feature.coordinate = coordinate.locationCoordinate
                feature.attributes = ["name": title, "stationID": id, "icon": waypoint ? "journey-waypoint" : id == "destination" ? "journey-destination" : "journey-boarding", "waypoint": waypoint ? 1 : id == "destination" ? 2 : 0, "minor": 0]; features[id] = feature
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
                // Two lines each number their platforms at one station; its name is read once.
                if index > 0, let before = option.rides[index - 1].train == nil && ride.train == nil ? option.rides[index - 1].alighting : nil,
                   before.stationID != ride.boarding.stationID, before.name == ride.boarding.name,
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
            tripStopsSource?.shape = MLNShapeCollectionFeature(shapes: features.keys.sorted().compactMap { features[$0] })
        }

        private func updateNearbyStations(force: Bool = false) {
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
                stations = Array(model.metadata.stations.values.filter { $0.coordinate.distance(to: center) < 1_000 }
                    .sorted { $0.coordinate.distance(to: center) < $1.coordinate.distance(to: center) }.prefix(model.stationBrowsing ? 32 : 18))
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

        private func updateStationAnchor() {
            guard !model.stationWalk.isActive, let map, let station = model.mapLabelStation else { return }
            let point = map.convert(station.coordinate.locationCoordinate, toPointTo: map)
            let visible = map.bounds.insetBy(dx: -20, dy: -20).contains(point)
            let global = visible ? map.convert(point, to: nil) : nil
            DispatchQueue.main.async { [weak self] in self?.overlay.update(global, zoom: map.zoomLevel) }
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

        private func setZoomProbeMode(_ mode: String) {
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

        private func recordTestCamera(_ mapView: MLNMapView) {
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

        private func point(_ coordinate: Coordinate?) -> MLNPointFeature? {
            guard let coordinate else { return nil }
            let feature = MLNPointFeature()
            feature.coordinate = coordinate.locationCoordinate
            return feature
        }

        private func focus(_ focus: MapFocus?, map: MLNMapView, duration: Double = 0.65) {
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
        private func savedCamera(_ camera: MLNMapCamera) -> MLNMapCamera {
            MLNMapCamera(lookingAtCenter: camera.centerCoordinate, altitude: camera.altitude, pitch: camera.pitch, heading: camera.heading)
        }

        private func showPoint(_ point: Coordinate, altitude: Double, heading: Double, pitch: Double,
                               map: MLNMapView, duration: Double) {
            moveCamera(MLNMapCamera(lookingAtCenter: point.locationCoordinate, altitude: altitude, pitch: pitch, heading: heading),
                       map: map, duration: duration)
        }

        private func moveCamera(_ camera: MLNMapCamera, map: MLNMapView, duration: Double) {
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
        private func signs(among coordinates: [Coordinate]) -> [RouteOverview.Sign] {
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
        private var buttonCorner: (width: Double, height: Double) { comparingRoutes ? (68, 72) : (68, 130) }
        private var comparingRoutes: Bool { model.planner.selected != nil && !model.planner.started }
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

#if DEBUG
        private func recordCameraSample(_ map: MLNMapView) {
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

        private func recordPreviewCamera(_ map: MLNMapView, fullyRendered: Bool) {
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
        private var followEngagedAt: CFTimeInterval = 0
        private var followLeadID = ""
        private var followLeadEast = 0.0, followLeadNorth = 0.0
        private var followSpeed = 0.0
        private var followLastPoint: Coordinate?
        private func followAim(_ pose: VehiclePose, at now: CFTimeInterval, dt: Double) -> Coordinate {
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

        /// A chase camera for a followed train: it settles behind the train and turns with the
        /// track, looking a little ahead while moving. At a platform it lifts and drifts slowly
        /// around the station, then swings back behind as the train leaves. Every change is eased,
        /// and Reduce Motion keeps the plain centred follow.
        private var chaseHeading: Double?
        private var chaseOrbit = 0.0
        /// How much closer or farther than its own framing the rider pinched the chase camera.
        private var chaseScale = 1.0
        private var chasePinched = false
        /// How far to one side of the train the rider turned the chase camera.
        private var chaseTurn = 0.0
        /// A high-speed train is 300 m long and covers 80 m a second: it is watched from higher up.
        private static func chaseHeight(_ train: ScheduledTrain) -> Double { train.kind == .hsr ? 900 : train.kind != nil ? 520 : 320 }
        private func chaseCamera(_ camera: MLNMapCamera, pose: VehiclePose, speed: Double, trainID: String, at date: Date, dt: Double) -> MLNMapCamera {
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

        private func captureDayPalette(_ style: MLNStyle) {
            dayPaints = [:]
            // Metro layers carry their own line colours in both appearances.
            for layer in style.layers where !layer.identifier.hasPrefix("metro-") {
                var paints: [String: NSExpression] = [:]
                if let layer = layer as? MLNBackgroundStyleLayer { paints["background"] = layer.backgroundColor }
                if let layer = layer as? MLNFillStyleLayer {
                    paints["fill"] = layer.fillColor; paints["outline"] = layer.fillOutlineColor
                    paints["pattern"] = layer.fillPattern
                }
                if let layer = layer as? MLNLineStyleLayer { paints["line"] = layer.lineColor }
                if let layer = layer as? MLNSymbolStyleLayer {
                    paints["text"] = layer.textColor; paints["halo"] = layer.textHaloColor
                    paints["labelField"] = layer.text
                }
                dayPaints[layer.identifier] = paints
            }
        }

        private func keepSelectedVehicleVisible(_ map: MLNMapView, at time: CFTimeInterval) {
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

        /// Terrain relief is baked ahead of time, as mainstream maps do, into one bundled
        /// Web-Mercator image for greater Taipei. Drawing it is a plain texture blend, so camera
        /// flights never wait on on-device elevation processing.
        /// Shaded hills: greater Taipei in fine detail inside the whole island, one fading into the other.
        private func installRelief(_ style: MLNStyle) {
            guard style.source(withIdentifier: "relief") == nil else { return }
            for (id, file, north, south, west, east) in [("relief-island", "hillshade-island", 25.40, 21.80, 119.95, 122.10),
                                                         ("relief", "hillshade-taipei", 25.36, 24.55, 120.95, 122.10)] {
                guard let url = Bundle.main.url(forResource: file, withExtension: "png"), let image = UIImage(contentsOfFile: url.path) else { continue }
                let quad = MLNCoordinateQuad(topLeft: CLLocationCoordinate2D(latitude: north, longitude: west),
                                             bottomLeft: CLLocationCoordinate2D(latitude: south, longitude: west),
                                             bottomRight: CLLocationCoordinate2D(latitude: south, longitude: east),
                                             topRight: CLLocationCoordinate2D(latitude: north, longitude: east))
                let source = MLNImageSource(identifier: id, coordinateQuad: quad, image: image)
                style.addSource(source)
                let layer = MLNRasterStyleLayer(identifier: id, source: source)
                layer.maximumZoomLevel = 15
                layer.rasterFadeDuration = NSExpression(forConstantValue: 0)
                if let water = style.layer(withIdentifier: "waterway_tunnel") { style.insertLayer(layer, below: water) }
                else { style.addLayer(layer) }
            }
            applyReliefAppearance()
        }
        private func applyReliefAppearance() {
            // Relief reads as a backdrop, like the mainstream maps: strongest when the whole region
            // is in view, eased off at city scale where buses and labels need the contrast.
            let peak = darkMode ? 0.5 : 0.78
            for id in ["relief-island", "relief"] {
                guard let layer = map?.style?.layer(withIdentifier: id) as? MLNRasterStyleLayer else { continue }
                layer.rasterOpacity = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"],
                    5, 0, 7, peak * 0.8, 9, peak, 10, peak * 0.85, 12, peak * 0.7, 13.5, peak * 0.35, 14.5, 0])
                // Dark mode keeps the shadows but dims the highlights so slopes do not glow; light mode
                // lifts the deepest shadows a little so valleys stay green rather than turning muddy.
                layer.maximumRasterBrightness = NSExpression(forConstantValue: darkMode ? 0.35 : 1)
                layer.minimumRasterBrightness = NSExpression(forConstantValue: darkMode ? 0 : 0.1)
            }
        }

        private func applyBasePalette(_ style: MLNStyle) {
            func color(_ value: String) -> NSExpression { NSExpression(forConstantValue: UIColor(liveHex: value)) }
            for (id, day) in dayPaints {
                guard let layer = style.layer(withIdentifier: id) else { continue }
                if let layer = layer as? MLNBackgroundStyleLayer {
                    layer.backgroundColor = darkMode ? color("#1C1D20") : day["background"]
                }
                if let layer = layer as? MLNFillStyleLayer {
                    let shade: String
                    if id.contains("water") { shade = "#1D3A52" }
                    else if ["park", "wood", "grass", "wetland", "cemetery", "pitch", "farmland"].contains(where: id.contains) { shade = "#21352A" }
                    else if id.contains("commercial") { shade = "#2B2826" }
                    else if id.contains("industrial") { shade = "#26252B" }
                    else if id.contains("building") { shade = "#2E3035" }
                    else if id.contains("hospital") { shade = "#33282B" }
                    else if id.contains("sand") { shade = "#2F2D25" }
                    else { shade = "#222327" }
                    layer.fillColor = darkMode ? color(shade) : day["fill"]
                    layer.fillOutlineColor = darkMode ? color(shade) : day["outline"]
                    // Only the road-area layer has a pattern. Writing a captured empty pattern
                    // back to ordinary fills stops them drawing, so water and parks vanished.
                    if id == "road_area_pattern" { layer.fillPattern = darkMode ? nil : day["pattern"] }
                }
                if let layer = layer as? MLNLineStyleLayer {
                    let shade: String
                    if id.contains("casing") { shade = "#151618" }
                    else if id.contains("water") { shade = "#24465F" }
                    else if id.contains("boundary") { shade = "#5A5D66" }
                    else if id.contains("motorway") { shade = "#7B6838" }
                    else if id.contains("trunk") { shade = "#5E5A4C" }
                    else if id.contains("rail") { shade = "#4A4C52" }
                    else { shade = "#45474D" }
                    layer.lineColor = darkMode ? color(shade) : day["line"]
                }
                if let layer = layer as? MLNSymbolStyleLayer {
                    if id.hasPrefix("poi") {
                        // Places keep their category colour, lifted for the dark map.
                        layer.textColor = darkMode ? Self.poiDarkTextColor : day["text"]
                    } else {
                        layer.textColor = darkMode ? color(id.contains("water") ? "#7FB2DA" : "#C7C9CF") : day["text"]
                    }
                    layer.textHaloColor = darkMode ? color("#1C1D20") : day["halo"]
                }
            }
        }

        private func applyAppearance(_ style: MLNStyle) {
            applyBasePalette(style)
            applyReliefAppearance()
            applyLabelLanguage(style)
            // Light map colours come from the bundled style; dark mode uses the
            // neutral palette in applyBasePalette. Route lines carry their own tint.
            (style.layer(withIdentifier: "selected-route-casing") as? MLNLineStyleLayer)?.lineColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#101215" : "#FFFFFF"))
            (style.layer(withIdentifier: "journey-walking-line") as? MLNLineStyleLayer)?.lineColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? MapChrome.walkingDark : MapChrome.walkingLight))
            (style.layer(withIdentifier: "journey-walking-casing") as? MLNLineStyleLayer)?.lineColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#101215" : "#FFFFFF"))
            (style.layer(withIdentifier: "journey-cycling-casing") as? MLNLineStyleLayer)?.lineColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#101215" : "#FFFFFF"))
            (style.layer(withIdentifier: "building-3d") as? MLNFillExtrusionStyleLayer)?.fillExtrusionColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#34363C" : "#E6E3DB"))
            for id in ["journey-stop-names", "journey-local-names", "journey-waypoint-names", "journey-destination-name", "nearby-station-names", "bike-station-counts"] {
                if let names = style.layer(withIdentifier: id) as? MLNSymbolStyleLayer {
                    names.textColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#F2F2F7" : "#1F3F66"))
                    names.textHaloColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#1C1D20" : "#FFFFFF"))
                    names.textHaloWidth = NSExpression(forConstantValue: 2)
                }
            }
            installMarkerImages(style)
        }

        private func applyLabelLanguage(_ style: MLNStyle) {
            for (id, fields) in dayPaints {
                guard let layer = style.layer(withIdentifier: id) as? MLNSymbolStyleLayer,
                      let original = fields["labelField"], String(describing: original.mgl_jsonExpressionObject).contains("name:zh") else { continue }
                layer.text = model.language == .english
                    ? NSExpression(mglJSONObject: ["coalesce", ["get", "name:en"], ["get", "name_en"], ["get", "name:latin"], ["get", "name"]]) : original
            }
        }

        func mapViewDidFailLoadingMap(_ mapView: MLNMapView, withError error: Error) {
            DispatchQueue.main.async { [weak self] in self?.model.mapError = "底圖載入失敗，仍可查站牌與到站資訊" }
        }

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
            let features = map.visibleFeatures(in: rect, styleLayerIdentifiers: Set(["nearby-station-dots", "nearby-station-names", "journey-stop-dots", "journey-destination-flag", "journey-local-dots", "journey-waypoint-dots", "journey-stop-names", "journey-local-names", "metro-station-dots", "metro-station-names", "metro-exit-labels", "rail-station-dots-major", "rail-station-dots-minor", "rail-station-names-major", "rail-station-names-minor"]))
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
            return map.visibleFeatures(in: rect, styleLayerIdentifiers: Set(["journey-stop-dots", "journey-stop-names"]))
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

        private var lastTappedPlace: MapPlaceSelection?
        private var lastTappedDark = false
        private func updateTappedPlace(_ style: MLNStyle) {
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
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
    }
}

/// A device dot is circular; every bus stop uses a bus symbol. This view does not intercept map gestures.
private final class DeviceLocationMarker: UIView {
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

#if DEBUG
/// Callback cadence is a simulator rendering measurement, not a physical-display FPS claim.
private final class ZoomPerformanceProbe {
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

/// Only nearby, budgeted places enter the symbol layout pipeline. Queries are
/// coalesced after gestures and reused inside a buffered geographic viewport.
private final class ViewportPlaceRenderer {
    /// How every tile place was drawn before the viewport budget (tile rank and class), kept so
    /// the legacy-poi probe still measures that cost. MapPlacePriority now decides what is shown.
    static func legacyFilter(_ layerID: String) -> [Any] {
        let landmarks = ["hospital", "college", "library", "park", "zoo", "museum", "attraction", "monument", "castle", "town_hall", "railway"]
        let ordinary = NativeBusMap.Coordinator.poiCategories.flatMap(\.classes).filter { !landmarks.contains($0) }
        let rank: [Any] = layerID == "poi_landmark" ? ["<=", ["get", "rank"], 3] : layerID == "poi" ? ["<=", ["get", "rank"], 25] :
            layerID == "poi_dense" ? ["all", [">", ["get", "rank"], 25], ["<=", ["get", "rank"], 120]] : [">", ["get", "rank"], 120]
        return ["all", ["match", ["get", "class"], layerID == "poi_landmark" ? landmarks : ordinary, true, false], ["has", "name"], rank]
    }
    /// Labels are pre-placed this far past each screen edge so a short pan shows places at once.
    private static let overscan: CGFloat = 120
    private weak var map: MLNMapView?
    private var source: MLNShapeSource?
    private var pending: DispatchWorkItem?
    private var trailing: DispatchWorkItem?
    private var generation = 0
    private var loadGeneration = 0
    private var lastEvaluation = 0.0
    private var lastPlacement = 0.0
    private var cacheBounds: GeoBounds?
    private var cacheBand = -1
    private var cacheAt = 0.0
    private var records: [String: MLNPointFeature] = [:]
    private var previous = Set<String>()
    private var lastStamp = ""
    private var lastCenter: Coordinate?
    private var lastZoom = -1.0
    private var lastHeading = -1.0
    private var lastPitch = -1.0
    private var lastInset = UIEdgeInsets.zero
    private var unpublished = false
    /// Whether a trip, a route or a bus is what the map is showing: shops then step aside, landmarks stay.
    var travelling: () -> Bool = { false }
    private var lastTravelling = false
    var interacting = false
    var flying = false
    var dataReady = false
    private var emptyAttempts = 0
    private var count = 0
    private var ringCount = 0
    private var candidates = 0
    private var queries = 0
    private var reuses = 0
    private var lastQueryMs = 0.0
    private var maxQueryMs = 0.0
    private var deferred = 0
    private var sourceCount = 0
    private let provider = PlaceTileProvider()
    private var loadTask: Task<Void, Never>?
    var diagnostics: [String: Any] {
        ["bounded": source != nil, "count": count, "ringCount": ringCount, "candidateCount": candidates, "queries": queries,
         "cacheReuses": reuses, "queryMs": lastQueryMs, "maxQueryMs": maxQueryMs,
         "deferred": deferred, "interacting": interacting, "flying": flying, "ready": dataReady,
         "travelling": lastTravelling, "band": cacheBand, "sourceCount": sourceCount, "budget": PlaceLabelBudget.maximum]
    }
    func install(map: MLNMapView, style: MLNStyle) {
        stop(); self.map = map; source = style.source(withIdentifier: "viewport-places") as? MLNShapeSource
        cacheBounds = nil; cacheBand = -1; records.removeAll(); previous.removeAll()
        lastStamp = ""; count = 0; ringCount = 0; lastCenter = nil; lastEvaluation = 0; lastPlacement = 0
        dataReady = false; emptyAttempts = 0; unpublished = false
        request()
    }
    func stop() {
        generation += 1; loadGeneration += 1
        pending?.cancel(); pending = nil; trailing?.cancel(); trailing = nil
        loadTask?.cancel(); loadTask = nil; source = nil
    }
    /// Gestures only hold back publication. A tile fetch already under way keeps going in
    /// the background so its places are ready the moment the map settles.
    func suspend() { generation += 1; pending?.cancel(); pending = nil; deferred += 1 }
    private func band(_ zoom: Double) -> Int { MapPlacePriority.band(zoom) }
    func request() {
        guard let map, source != nil else { return }
        let now = CACurrentMediaTime()
        guard now - lastEvaluation >= 0.25 else {
            // Never drop the last request of a burst: the map stops rendering once it is idle.
            if trailing == nil {
                let job = DispatchWorkItem { [weak self] in self?.trailing = nil; self?.request() }
                trailing = job
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.26 - (now - lastEvaluation), execute: job)
            }
            return
        }
        lastEvaluation = now
        guard !interacting, !flying else { return }
        let center = Coordinate(latitude: map.centerCoordinate.latitude, longitude: map.centerCoordinate.longitude)
        let footprint = map.bounds.inset(by: map.contentInset)
        guard footprint.width > 40, footprint.height > 40 else { return }
        let scale = 40_075_016.0 * cos(center.latitude * .pi / 180) / (512 * pow(2, map.zoomLevel))
        let distance = max(5, scale * 28)
        let needs = lastCenter.map { $0.distance(to: center) > distance } ?? true
        let changed = needs || unpublished || travelling() != lastTravelling || band(map.zoomLevel) != cacheBand || abs(map.zoomLevel - lastZoom) > 0.25 ||
            abs(map.direction - lastHeading) > 12 || abs(map.camera.pitch - lastPitch) > 8 || lastInset != map.contentInset
        let emptyRetry = records.isEmpty && emptyAttempts < 3 && now - cacheAt > 2
        guard changed || emptyRetry else { return }
        guard pending == nil else { return }
        let token = generation
        let job = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.pending = nil
            guard !self.interacting, !self.flying else { self.deferred += 1; return }
            self.refresh()
        }
        pending = job
        // Places already loaded for this area appear almost at once; new ones wait a beat so a
        // quick follow-up gesture does not pay for a layout it will immediately discard.
        let delay = unpublished ? 0.08 : max(0.16, 0.65 - (now - lastPlacement))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: job)
    }
    private func bounds(_ rect: CGRect, map: MLNMapView) -> GeoBounds? {
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
            .map { map.convert($0, toCoordinateFrom: map) }
        guard corners.allSatisfy({ $0.latitude.isFinite && $0.longitude.isFinite && abs($0.latitude) < 85 && abs($0.longitude) <= 180 }) else { return nil }
        return GeoBounds(south: corners.map(\.latitude).min()!, west: corners.map(\.longitude).min()!,
                         north: corners.map(\.latitude).max()!, east: corners.map(\.longitude).max()!)
    }
    private func covers(_ outer: GeoBounds, _ inner: GeoBounds) -> Bool {
        outer.south <= inner.south && outer.north >= inner.north && outer.west <= inner.west && outer.east >= inner.east
    }
    private func refresh() {
        guard !interacting, !flying, let map, let source else { return }
        let now = CACurrentMediaTime(), zoom = map.zoomLevel, currentBand = band(zoom)
        let viewport = map.bounds.inset(by: map.contentInset)
        guard viewport.width > 40, viewport.height > 40 else { return }
        if currentBand == 0 {
            if count + ringCount != 0 { source.shape = nil; count = 0; ringCount = 0; previous.removeAll(); lastStamp = "" }
            cacheBounds = nil; records.removeAll(); cacheAt = now; cacheBand = 0; emptyAttempts = 3; unpublished = false
            remember(map, at: now); return
        }
        // A tilted camera already sees far ahead; a ring past its top edge would reach toward
        // the horizon and multiply the area to load for little benefit.
        let outer = ring(for: map)
        guard let needed = bounds(viewport.insetBy(dx: -outer - 16, dy: -outer - 16), map: map),
              let buffered = bounds(viewport.insetBy(dx: -outer - 80, dy: -outer - 80), map: map) else { return }
        let reuse = cacheBounds.map { covers($0, needed) } == true && currentBand == cacheBand && !records.isEmpty
        if reuse { reuses += 1; publish(map, source: source, zoom: zoom, viewport: viewport); return }
        // A fetch for an older area finishes first and then asks again (see below).
        guard loadTask == nil else { return }
        let token = loadGeneration
        let started = CACurrentMediaTime()
        queries += 1
        let eligibleZoom = MapPlacePriority.zoomSteps[currentBand - 1]
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.loadGeneration == token { self.loadTask = nil } }
            do {
                let values = try await self.provider.places(in: buffered, zoom: eligibleZoom)
                try Task.checkCancellation()
                guard self.loadGeneration == token, self.source != nil else { return }
                self.sourceCount = values.count
                self.lastQueryMs = (CACurrentMediaTime() - started) * 1000
                self.maxQueryMs = max(self.maxQueryMs, self.lastQueryMs)
                var fresh: [String: MLNPointFeature] = [:]
                fresh.reserveCapacity(values.count)
                for (place, priority) in values {
                    let feature = MLNPointFeature(); feature.coordinate = place.coordinate.locationCoordinate
                    feature.identifier = place.id
                    // `tier` picks the style layer; `rank` orders labels there and in the budget below.
                    var attributes: [String: Any] = ["class": place.kind, "tier": priority.tier.rawValue, "rank": priority.score]
                    for (key, value) in place.names { attributes[key] = value }
                    feature.attributes = attributes; fresh[place.id] = feature
                }
                self.records = fresh; self.cacheBounds = buffered; self.cacheBand = currentBand; self.cacheAt = CACurrentMediaTime()
                self.emptyAttempts = fresh.isEmpty ? self.emptyAttempts + 1 : 0
                // Publish now if the map is still, otherwise as soon as it settles. If the camera
                // moved on meanwhile, the next request reuses or replaces this area.
                self.unpublished = true
                self.loadTask = nil
                self.lastEvaluation = 0
                self.request()
            } catch {
                if self.loadGeneration == token { self.cacheAt = CACurrentMediaTime(); self.emptyAttempts += 1 }
            }
        }
    }
    private func ring(for map: MLNMapView) -> CGFloat { map.camera.pitch > 20 ? 40 : Self.overscan }
    private func publish(_ map: MLNMapView, source: MLNShapeSource, zoom: Double, viewport: CGRect) {
        let projected = records.map { id, feature -> PlaceLabelCandidate in
            let pixel = map.convert(feature.coordinate, toPointTo: map)
            let tier = (feature.attribute(forKey: "tier") as? NSNumber)?.intValue
            let rank = (feature.attribute(forKey: "rank") as? NSNumber)?.doubleValue ?? 999999
            return PlaceLabelCandidate(id: id, x: pixel.x - viewport.minX, y: pixel.y - viewport.minY,
                                       rank: rank, landmark: tier == MapPlacePriority.Tier.sight.rawValue)
        }
        candidates = projected.count
        let ids = PlaceLabelBudget.select(projected, zoom: zoom, width: viewport.width, height: viewport.height,
                                          previous: previous, overscan: Double(ring(for: map)), landmarksOnly: travelling()).sorted()
        // Identifiers already carry the class, name and position of each place.
        let stamp = ids.joined(separator: "|")
        if stamp != lastStamp {
            source.shape = MLNShapeCollectionFeature(shapes: ids.compactMap { records[$0] })
            lastStamp = stamp; previous = Set(ids)
            let onScreen = Set(projected.lazy.filter {
                $0.x >= -48 && $0.x <= viewport.width + 48 && $0.y >= -48 && $0.y <= viewport.height + 48
            }.map(\.id))
            count = ids.filter(onScreen.contains).count; ringCount = ids.count - count
        }
        unpublished = false
        remember(map, at: CACurrentMediaTime())
    }
    private func remember(_ map: MLNMapView, at time: Double) {
        lastCenter = Coordinate(latitude: map.centerCoordinate.latitude, longitude: map.centerCoordinate.longitude)
        lastZoom = map.zoomLevel; lastHeading = map.direction; lastPitch = map.camera.pitch
        lastInset = map.contentInset; lastPlacement = time; lastTravelling = travelling()
    }
}

/// Actor isolation keeps HTTP, protobuf decoding and geographic scans off the UI thread.
private actor PlaceTileProvider {
    private struct Configuration: Decodable { let tiles: [String]; let maxzoom: Int? }
    private var configuration: Configuration?
    /// Only places the map draws, each ranked once when its tile is decoded.
    private var cache: [String: [(MapPlace, MapPlacePriority)]] = [:]
    private var order: [String] = []
    /// Tile URLs carry the data version, so a dedicated disk cache can serve them across
    /// launches without a second download of what the map itself already fetched once.
    private let session: URLSession = {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("place-tiles", isDirectory: true)
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 96 * 1024 * 1024, directory: folder)
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()
    private let agent = "TaipeiBus/" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1")
    private func bytes(_ url: URL, policy: URLRequest.CachePolicy) async throws -> Data {
        guard url.scheme == "https", url.host == "tiles.openfreemap.org" else { throw FeedError.invalid("Place tile endpoint") }
        var request = URLRequest(url: url, cachePolicy: policy, timeoutInterval: 20)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 8 * 1024 * 1024 else { throw FeedError.invalid("Place tile response") }
        return data
    }
    /// The places in `bounds` that may be shown from `zoom` (one of MapPlacePriority.zoomSteps).
    func places(in bounds: GeoBounds, zoom eligibleZoom: Double) async throws -> [(MapPlace, MapPlacePriority)] {
        if configuration == nil {
            // The tile list names the current data version; revalidate it so an old cached
            // version that the server has retired never leaves the map without places.
            let data = try await bytes(URL(string: "https://tiles.openfreemap.org/planet")!, policy: .useProtocolCachePolicy)
            configuration = try JSONDecoder().decode(Configuration.self, from: data)
        }
        guard let configuration, let template = configuration.tiles.first else { return [] }
        var zoom = min(14, max(0, configuration.maxzoom ?? 14)), size = 1 << zoom
        func tileX(_ longitude: Double) -> Int { min(size - 1, max(0, Int(floor((longitude + 180) / 360 * Double(size))))) }
        func tileY(_ latitude: Double) -> Int {
            let value = min(85, max(-85, latitude)) * .pi / 180
            return min(size - 1, max(0, Int(floor((1 - log(tan(value) + 1 / cos(value)) / .pi) / 2 * Double(size)))))
        }
        var west = tileX(bounds.west), east = tileX(bounds.east), north = tileY(bounds.north), south = tileY(bounds.south)
        while (east - west + 1) * (south - north + 1) > 16 && zoom > 10 {
            zoom -= 1; size = 1 << zoom
            west = tileX(bounds.west); east = tileX(bounds.east); north = tileY(bounds.north); south = tileY(bounds.south)
        }
        guard east >= west, south >= north, (east - west + 1) * (south - north + 1) <= 16 else { return [] }
        var result: [String: (MapPlace, MapPlacePriority)] = [:]
        var failures = 0, tiles = 0
        for x in west...east { for y in north...south {
            try Task.checkCancellation()
            tiles += 1
            let key = "\(zoom)/\(x)/\(y)"
            let points: [(MapPlace, MapPlacePriority)]
            if let cached = cache[key] { points = cached }
            else {
                let text = template.replacingOccurrences(of: "{z}", with: String(zoom)).replacingOccurrences(of: "{x}", with: String(x)).replacingOccurrences(of: "{y}", with: String(y))
                guard let url = URL(string: text) else { continue }
                // One unreachable tile leaves a gap instead of blanking the whole screen.
                do {
                    points = try MapPlaceTile.decode(try await bytes(url, policy: .returnCacheDataElseLoad), zoom: zoom, x: x, y: y)
                        .compactMap { place in MapPlacePriority(place).map { (place, $0) } }
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    failures += 1; continue
                }
                cache[key] = points; order.removeAll { $0 == key }; order.append(key)
                if order.count > 24 { cache.removeValue(forKey: order.removeFirst()) }
            }
            for (point, priority) in points where point.coordinate.latitude >= bounds.south && point.coordinate.latitude <= bounds.north &&
                point.coordinate.longitude >= bounds.west && point.coordinate.longitude <= bounds.east {
                // Only places the current zoom band can draw compete for the hand-off below.
                if priority.minimumZoom <= eligibleZoom { result[point.id] = (point, priority) }
            }
        } }
        if failures > 0, failures == tiles {
            // Every tile failed: the cached tile list may name a retired data version.
            self.configuration = nil
            throw FeedError.invalid("Place tiles unavailable")
        }
        let center = Coordinate(latitude: (bounds.south + bounds.north) / 2, longitude: (bounds.west + bounds.east) / 2)
        let keyed = result.values.map { place, priority in
            (place: place, priority: priority, distance: Int(place.coordinate.distance(to: center) / 20))
        }
        let ordered = keyed.sorted { a, b in
            if (a.priority.tier == .sight) != (b.priority.tier == .sight) { return a.priority.tier == .sight }
            if a.distance != b.distance { return a.distance < b.distance }
            return a.priority.score == b.priority.score ? a.place.id < b.place.id : a.priority.score < b.priority.score
        }
        // A pathological dense tile never delivers thousands of UIKit objects.
        return ordered.prefix(512).map { ($0.place, $0.priority) }
    }
}

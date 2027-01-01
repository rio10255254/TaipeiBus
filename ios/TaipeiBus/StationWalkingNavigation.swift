import SwiftUI
import MapKit
import TransitCore

/// One verified pedestrian route format shared by journey and station walking.
enum PedestrianPath {
    static func leg(_ route: MKRoute, from: Coordinate, to: Coordinate,
                    transport: MKDirectionsTransportType = .walking, openStart: Bool = false, openEnd: Bool = false) -> WalkingLeg? {
        guard route.polyline.pointCount >= 2, route.distance.isFinite, route.distance >= 0,
              route.expectedTravelTime.isFinite, route.expectedTravelTime >= 0 else { return nil }
        var points = Array(repeating: CLLocationCoordinate2D(), count: route.polyline.pointCount)
        route.polyline.getCoordinates(&points, range: NSRange(location: 0, length: points.count))
        let coordinates = points.map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
        // Walking directions start at the public footpath, not necessarily at an
        // indoor GPS fix. Cycling retains its stricter station-to-station bound.
        let offset = transport == .walking ? AnchoredPedestrianPath.maximumWalkingAccess : 50
        guard let anchored = AnchoredPedestrianPath.make(coordinates, from: from, to: to, maximumOffset: offset,
                                                         openStart: openStart && transport == .walking, openEnd: openEnd && transport == .walking) else { return nil }
        var leg = WalkingLeg(from: from, to: to)
        leg.coordinates = anchored.coordinates
        leg.distance = route.distance + anchored.accessDistance
        leg.duration = route.expectedTravelTime + anchored.accessDistance / BikeRouting.walkingSpeed
        if anchored.startGap > offset { leg.offPathStart = anchored.startGap }
        if anchored.endGap > offset { leg.offPathEnd = anchored.endGap }
        leg.instructions = route.steps.map(\.instructions).filter { !$0.isEmpty }
        let road = RouteLine(coordinates: anchored.coordinates)
        leg.road = road
        leg.turns = WalkingTurn.make(steps: route.steps.map { step in
            let points = step.polyline.points()
            return (step.instructions, (0..<step.polyline.pointCount).map {
                Coordinate(latitude: points[$0].coordinate.latitude, longitude: points[$0].coordinate.longitude)
            })
        }, on: road)
        return leg
    }
}

@MainActor
final class StationWalkingNavigation: ObservableObject {
    @Published private(set) var target: Station?
    @Published private(set) var leg: WalkingLeg?
    @Published private(set) var progress: WalkingProgress?
    @Published private(set) var calculating = false
    @Published private(set) var issue: String?
    @Published private(set) var revision = 0
    @Published private(set) var routeRevision = 0
    private var task: Task<Void, Never>?
    private var request: MKDirections?
    private var generation = UUID()
    private var requestedAt = Date.distantPast
    private var waitingForLocation = false
    var isActive: Bool { target != nil }
    var coordinates: [Coordinate] { progress?.remainingCoordinates ?? leg?.coordinates ?? [] }
    var remainingDistance: Double? { progress?.remainingDistance ?? leg?.distance }
    var remainingSeconds: Double? { progress?.remainingSeconds ?? leg?.duration }
    var currentInstruction: String {
        let along = progress?.match?.along ?? 0, turns = leg?.turns ?? []
        return turns.first(where: { $0.along > along + 8 })?.text ?? turns.last?.text ?? AppText.text("沿橘色路線步行")
    }
    var nextTurn: (turn: WalkingTurn, meters: Double)? {
        guard let leg, let progress, progress.hasConfirmedProgress, let along = progress.match?.along,
              let turn = WalkingTurn.next(leg.turns, after: along) else { return nil }
        return (turn, turn.along - along)
    }
    var locationConfirmed: Bool {
        progress?.locationConfirmed == true && progress?.lastFix.map { Date().timeIntervalSince($0) <= 20 } == true
    }
    func begin(_ station: Station, location: LocationService) {
        cancel(); target = station
        update(location: location)
    }
    func update(location: LocationService) {
        guard let target else { return }
        guard let coordinate = location.usableCoordinate else {
            waitingForLocation = true
            issue = location.message ?? AppText.text("正在取得目前位置"); return
        }
        if waitingForLocation { waitingForLocation = false; issue = nil }
        if leg == nil { if !calculating, Date().timeIntervalSince(requestedAt) >= 20 { calculate(from: coordinate, to: target) }; return }
        guard let accuracy = location.accuracy, let timestamp = location.updatedAt, var value = progress else { return }
        let now = Date()
        _ = value.update(coordinate: coordinate, accuracy: accuracy, timestamp: timestamp, now: now)
        progress = value; revision += 1
        if value.needsReroute, !calculating, now.timeIntervalSince(requestedAt) >= 20 {
            calculate(from: coordinate, to: target)
        }
    }
    func retry(location: LocationService) {
        guard let target else { return }
        location.request()
        if let coordinate = location.usableCoordinate { calculate(from: coordinate, to: target) }
    }
    private func calculate(from: Coordinate, to station: Station) {
        task?.cancel(); request?.cancel()
        let token = UUID(); generation = token; calculating = true; issue = nil; requestedAt = Date()
        let directions = MKDirections.Request()
        directions.source = TravelPlace(name: AppText.text("目前位置"), address: "", coordinate: from).mapItem
        directions.destination = TravelPlace(name: station.localizedName, address: station.address, coordinate: station.coordinate).mapItem
        directions.transportType = .walking; directions.requestsAlternateRoutes = true
        let operation = MKDirections(request: directions); request = operation
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let response = try await DirectionsRequestGate.shared.calculate(operation, priority: .navigation)
                guard !Task.isCancelled, generation == token, target?.id == station.id else { return }
                let usable = response.routes.compactMap { route -> (MKRoute, WalkingLeg)? in
                    PedestrianPath.leg(route, from: from, to: station.coordinate, openStart: true).map { (route, $0) }
                }.min { $0.0.expectedTravelTime < $1.0.expectedTravelTime }
                calculating = false; request = nil
                guard let path = usable?.1 else { issue = AppText.text("暫時找不到步行路線"); return }
                leg = path
                progress = WalkingProgress(coordinates: path.coordinates, distance: path.distance ?? 0, seconds: path.duration ?? 0)
                routeRevision += 1; revision += 1
            } catch {
                if generation == token, !Task.isCancelled { calculating = false; request = nil; issue = AppText.text("步行路線暫時無法更新") }
            }
        }
    }
    func cancel() {
        task?.cancel(); task = nil; request?.cancel(); request = nil; generation = UUID()
        requestedAt = .distantPast; waitingForLocation = false
        target = nil; leg = nil; progress = nil; calculating = false; issue = nil; revision += 1
    }
#if DEBUG
    func auditRoute(_ path: WalkingLeg, to station: Station) {
        cancel(); target = station; leg = path
        progress = WalkingProgress(coordinates: path.coordinates, distance: path.distance ?? 0, seconds: path.duration ?? 0)
    }
#endif
}

struct StationWalkingDock: View {
    @ObservedObject var model: TransitAppModel
    @ObservedObject var navigation: StationWalkingNavigation
    var body: some View {
        if let station = navigation.target {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        BilingualName(station).liveFont(.headline, weight: .bold).lineLimit(2)
                        Text(station.localizedBearing).liveFont(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button { Haptics.ended(); model.finishStationWalk() } label: {
                        Image(systemName: "xmark").liveFont(.subheadline, weight: .bold).frame(width: 44, height: 44)
                    }
                    .buttonStyle(MapActionStyle(tint: Color.primary))
                    .accessibilityLabel(AppText.text("返回站牌")).accessibilityIdentifier("station-walk-close")
                }
                // A way already on the map stays through a tunnel or a moment without a connection.
                if navigation.calculating, navigation.leg == nil {
                    HStack { ProgressView(); Text(AppText.text("正在規劃步行路線")) }.liveFont(.subheadline)
                } else if let issue = navigation.issue, navigation.leg == nil || model.location.permissionDenied {
                    Text(issue).liveFont(.subheadline).foregroundStyle(.secondary)
                    if model.location.permissionDenied {
                        Button(AppText.text("開啟定位設定")) {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }.secondaryAction()
                    } else {
                        Button(AppText.text("重試")) { navigation.retry(location: model.location) }.secondaryAction()
                    }
                } else if navigation.leg != nil {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        HStack(alignment: .firstTextBaseline, spacing: 18) {
                            VStack(alignment: .leading, spacing: 1) {
                                let minutes = navigation.remainingSeconds.map { AppText.text("約 %@ 分", max(1, Int(ceil($0 / 60)))) } ?? "—"
                                let distance = navigation.remainingDistance.map(distanceLabel) ?? "—"
                                Text(minutes).liveFont(.title3, weight: .bold).monospacedDigit().liveNumericText(minutes, countsDown: true)
                                Text(distance).liveFont(.subheadline).foregroundStyle(.secondary).monospacedDigit().liveNumericText(distance, countsDown: true)
                            }
                            if let note = navigation.calculating ? AppText.text("正在規劃步行路線") : navigation.issue ?? (navigation.locationConfirmed ? nil : AppText.text("定位確認中")) {
                                Text(note).liveFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }.accessibilityElement(children: .combine).accessibilityIdentifier("station-walk-progress")
                    }
                    HStack(spacing: 12) {
                        Button { model.showStationWalkOverview() } label: {
                            Label(AppText.text("全程"), systemImage: "map").lineLimit(1).frame(maxWidth: .infinity, minHeight: 50)
                        }.buttonStyle(MapActionStyle()).accessibilityIdentifier("station-walk-overview")
                        Button { Haptics.success(); model.finishStationWalk() } label: {
                            Text(AppText.text("已到站牌")).lineLimit(1).frame(maxWidth: .infinity, minHeight: 50)
                        }.buttonStyle(MapActionStyle(prominent: !navigation.locationConfirmed || (navigation.remainingDistance ?? 0) <= 80))
                            .accessibilityIdentifier("station-walk-arrive")
                    }.liveFont(.body, weight: .semibold)
                }
            }
            .smoothChanges(navigation.calculating)
            .smoothChanges(navigation.issue)
            .journeyDockSurface()
                .accessibilityElement(children: .contain).accessibilityIdentifier("station-walk-navigation")
        }
    }
}

/// The corner ahead: which way as an arrow, onto what, and how far it still is.
struct WalkingTurnRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let turn: WalkingTurn
    let meters: Double
    var body: some View {
        let distance = distanceLabel(WalkingTurn.shownMeters(meters))
        (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 14))) {
            HStack(spacing: 14) {
                Image(systemName: turn.direction.symbol).font(.system(size: 28, weight: .bold)).frame(width: 40)
                    .symbolSwap(turn.direction)
                Text(turn.text).liveFont(.title3, weight: .bold).lineLimit(3).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.layoutPriority(1)
            Text(distance).liveFont(.title2, weight: .bold, design: .rounded).monospacedDigit().lineLimit(1).fixedSize()
                .liveNumericText(distance, countsDown: true)
        }
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(distance + " · " + turn.text).accessibilityIdentifier("walking-turn")
    }
}
/// One tap in the hand when the corner is there, for a phone that is held but not looked at.
struct TurnTap: ViewModifier {
    let turn: (turn: WalkingTurn, meters: Double)?
    func body(content: Content) -> some View {
        content.sensoryFeedback(.impact(weight: .medium), trigger: turn.flatMap { $0.meters <= 25 ? $0.turn.along : nil }) { _, new in new != nil }
    }
}

/// Turn-by-turn walking guidance in the same dark banner as bus navigation.
struct StationWalkBanner: View {
    @ObservedObject var navigation: StationWalkingNavigation
    var body: some View {
        if navigation.target != nil, navigation.leg != nil {
            VStack(alignment: .leading, spacing: 0) {
                if let next = navigation.nextTurn {
                    WalkingTurnRow(turn: next.turn, meters: next.meters).padding(.horizontal, 16).padding(.vertical, 14)
                } else {
                    HStack(spacing: 14) {
                        Image(systemName: "figure.walk").font(.system(size: 30, weight: .semibold)).frame(width: 40)
                            .symbolBounce(navigation.currentInstruction)
                        Text(navigation.currentInstruction).liveFont(.title3, weight: .bold).lineLimit(3).minimumScaleFactor(0.8)
                            .accessibilityIdentifier("station-walk-instruction")
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14)
                }
            }
            .modifier(InstructionBannerSurface())
            .smoothChanges(navigation.currentInstruction)
            .modifier(TurnTap(turn: navigation.nextTurn))
        }
    }
}

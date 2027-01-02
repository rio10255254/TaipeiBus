import SwiftUI
import TransitCore

/// Only this small label observes map frame positions. The rest of the UI isn't rebuilt per frame.
@MainActor
final class MapSelectionOverlay: ObservableObject {
    @Published private(set) var windowPoint: CGPoint?
    /// The rider's location dot in window space; a label should not hide where the rider is.
    var userPoint: CGPoint?
    private var lastUpdate: CFTimeInterval = 0
    @Published private(set) var compactStation = false
#if DEBUG
    @Published private(set) var cameraState = ""
    private var lastCameraUpdate: CFTimeInterval = 0
    /// How often a label shown on the map was taken away.
    private(set) var hides = 0
    func recordCamera(_ state: [String: Any]) {
        let time = CACurrentMediaTime()
        guard time - lastCameraUpdate > 0.5, let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }
        lastCameraUpdate = time
        if cameraState != text { cameraState = text }
    }
#endif
    /// Map zoom at the last update, so a label can keep clear of a long vehicle's body.
    private(set) var zoom: Double = 16
    func update(_ point: CGPoint?, zoom: Double? = nil) {
        if let zoom {
            self.zoom = zoom
            if zoom < 13.2, !compactStation { compactStation = true }
            else if zoom > 13.8, compactStation { compactStation = false }
        }
        let time = CACurrentMediaTime()
        guard point == nil || time - lastUpdate > 1.0 / 60 else { return }
        if let old = windowPoint, let point, hypot(old.x - point.x, old.y - point.y) < 0.25 { return }
#if DEBUG
        if point == nil, windowPoint != nil { hides += 1 }
#endif
        if windowPoint != point { windowPoint = point }
        lastUpdate = time
    }
}

#if DEBUG
struct DebugMapCameraText: View {
    @ObservedObject var overlay: MapSelectionOverlay
    var body: some View {
        Text("Map state").font(.system(size: 1)).foregroundStyle(.clear).accessibilityLabel(overlay.cameraState)
            .frame(width: 1, height: 1).accessibilityIdentifier("map-camera-state").allowsHitTesting(false)
    }
}
#endif

struct MapContextLabels: View {
    @ObservedObject var model: TransitAppModel
    @ObservedObject var overlay: MapSelectionOverlay
    var bottomClearance: CGFloat = 210
    /// Space taken by the navigation banner above the map controls.
    var topClearance: CGFloat = 0
    /// The capsules at the top left, in the window; empty when there are none.
    var notes = CGRect.zero
    @State private var expandedStationID: String?
    @State private var labelSize = CGSize(width: 280, height: 86)
    let showDetails: () -> Void
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }

    var body: some View {
        GeometryReader { geometry in
            if let point = overlay.windowPoint, model.mapLabelStation != nil || model.selectedVehicleID != nil || model.selectedTrainID != nil {
                let frame = geometry.frame(in: .global)
                let anchor = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
                let vehicle = model.selectedVehicleID != nil || model.selectedTrainID != nil
                let expanded = expandedStationID == model.mapLabelStation?.id && expandedStationID != nil
                let width = min(!vehicle && overlay.compactStation && !expanded ? 200.0 : 280.0, geometry.size.width - 32)
                let freeTop: CGFloat = (model.routeBoardingStop != nil && !vehicle ? 170 : vehicle ? 64 : 140) + topClearance
                let available = CGRect(x: 16, y: freeTop, width: geometry.size.width - 32,
                    height: max(1, geometry.size.height - bottomClearance - 12 - freeTop))
                // The right-hand glass control stack and the compass beneath it.
                let obstacles = [CGRect(x: geometry.size.width - 76, y: topClearance, width: 76, height: 224)]
                    + (notes.width > 1 && notes.height > 1 ? [CGRect(x: notes.minX - frame.minX, y: notes.minY - frame.minY, width: notes.width, height: notes.height).insetBy(dx: -8, dy: -8)] : [])
                    + (overlay.userPoint.map { [CGRect(x: $0.x - frame.minX - 28, y: $0.y - frame.minY - 28, width: 56, height: 56)] } ?? [])
                // A train may point any way and be 40 to 300 m long; reserve its whole body,
                // sized from the current zoom, so the card never sits on top of it.
                let body = max(18.4, model.selectedTrainLength / 2)
                let metresPerPoint = 70_400 / pow(2, overlay.zoom)
                let half = min(150, max(20, body / metresPerPoint + 6))
                // A stop's pin stands on its place, 39 points tall: the label sits above the pin, not on it.
                let labelledArea = model.selectedTrainID != nil ? CGRect(x: anchor.x - half, y: anchor.y - half, width: half * 2, height: half * 2)
                    : vehicle ? nil : CGRect(x: anchor.x - 15, y: anchor.y - 39, width: 30, height: 39)
                let placement = MapLabelPlacement.frame(anchor: anchor, size: CGSize(width: width, height: labelSize.height),
                    inside: available, avoiding: obstacles, anchorArea: labelledArea)
                let tip = CGPoint(x: anchor.y < placement.minY || anchor.y > placement.maxY ? placement.midX : min(placement.maxX, max(placement.minX, anchor.x)),
                                  y: min(placement.maxY, max(placement.minY, anchor.y)))
                Path { path in
                    path.move(to: !vehicle && placement.maxY < anchor.y ? CGPoint(x: anchor.x, y: anchor.y - 39) : anchor); path.addLine(to: tip)
                }
                    .stroke(Color.accentColor.opacity(0.6), style: StrokeStyle(lineWidth: 1, lineCap: .round)).allowsHitTesting(false)
                MapContextLabelContent(model: model, signature: "\(model.snapshot.revision):\(model.metroRevision):\(model.metroPlatformEvents.first?.observedAt.timeIntervalSince1970 ?? 0):\(model.mapLabelStation?.id ?? ""):\(model.selectedVehicleID ?? ""):\(model.selectedTrainID ?? ""):\(model.followingTrain):\(model.language.rawValue):\(expanded):\(overlay.compactStation)",
                    expanded: expanded, compact: overlay.compactStation,
                    toggle: {
#if DEBUG
                        model.recordMapTap(expanded ? "station-collapse" : "station-expand")
#endif
                        expandedStationID = expanded ? nil : model.mapLabelStation?.id
                        Haptics.selection()
                    }, showDetails: showDetails)
                    .equatable().frame(width: width).fixedSize(horizontal: false, vertical: true)
                    // Measured on the label itself, so opening it moves it up and never down over its pin.
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                        if size.height > 0, abs(size.height - labelSize.height) > 0.5 { labelSize = size }
                    }
                    .position(x: placement.midX, y: placement.midY)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottom)))
            }
        }
        .onChange(of: model.mapLabelStation?.id) { _, _ in expandedStationID = nil }
        .onChange(of: overlay.compactStation) { _, compact in if compact { expandedStationID = nil } }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: overlay.windowPoint != nil)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: expandedStationID)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: overlay.compactStation)
    }

}

private struct MapContextLabelContent: View, Equatable {
    @ObservedObject var model: TransitAppModel
    let signature: String
    let expanded: Bool
    let compact: Bool
    let toggle: () -> Void
    let showDetails: () -> Void
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.signature == rhs.signature }
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }

    @ViewBuilder var body: some View {
        if let station = model.mapLabelStation {
            TimelineView(.periodic(from: .now, by: 15)) { timeline in
                let all = StationArrival.rows(station: station, metadata: model.metadata, snapshot: model.snapshot, now: timeline.date)
                let arrivals = model.routeBoardingStop.map { stop in all.filter { $0.stop.id == stop.id } } ?? all
                let first = arrivals.first
                VStack(spacing: 4) {
                    Button(action: toggle) {
                        HStack(spacing: 6) {
                            if compact && !expanded {
                                Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                                Text(station.localizedName).font(.caption.weight(.semibold)).lineLimit(1)
                                if let first, first.estimateSeconds != nil || station.mode == .bus { Text(first.busLabel).font(.caption).monospacedDigit() }
                            } else {
                                Image(systemName: station.mode == .bus ? "mappin.circle.fill" : station.mode.isTrain ? "train.side.front.car" : "tram.circle.fill").foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 1) {
                                    BilingualName(station).font(.headline).lineLimit(2)
                                    Text(station.mode == .bus ? station.localizedBearing : station.mode.isTrain ? model.metroLines(at: station) : model.metadata.metro.station(station.id)?.code ?? "").font(.caption).foregroundStyle(Color(uiColor: .secondaryLabel))
                                }
                            }
                            // One chevron that turns over, so opening and closing read as the same motion.
                            Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                                .rotationEffect(.degrees(expanded ? 180 : 0))
                        }.frame(minHeight: 44).contentShape(Rectangle()).mapLabelSurface()
                    }.buttonStyle(.plain).accessibilityIdentifier("map-station-expand")
                        .accessibilityValue(expanded ? AppText.text("已展開") : AppText.text("已收合"))
                    if !compact || expanded, let first {
                        Button {
                            if let route = first.route { model.selectRoute(route, direction: first.stop.direction, boardingStopID: first.stop.id) }
                        } label: {
                            HStack(spacing: 5) {
                                RouteBadge(name: first.route.map { $0.mode == .bus ? $0.localizedName : $0.lineCode } ?? first.stop.routeID, tintName: first.route?.name ?? first.stop.routeID, compact: true)
                                // A platform serves both ways; the time says nothing without its direction.
                                if station.mode != .bus, let route = first.route {
                                    Text(route.towardLabel(direction: first.stop.direction)).lineLimit(1)
                                }
                                Text(first.estimateSeconds != nil || station.mode == .bus ? first.busLabel :
                                        model.metroStationWaitLabel(serviceID: first.stop.serviceID, direction: first.stop.direction, stationID: first.stop.stationID, at: Date())).fontWeight(.semibold).monospacedDigit().liveNumericText(first.estimateSeconds, countsDown: true)
                                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            }.font(.caption).padding(.leading, 4).padding(.trailing, 10).frame(minHeight: 32)
                                .background(.regularMaterial, in: Capsule())
                                .overlay { Capsule().stroke(Color.primary.opacity(0.1), lineWidth: 0.5) }
                        }.buttonStyle(PhonePressStyle()).accessibilityHint(AppText.text("官方下一班時間"))
                    }
                    if expanded {
                        if let row = first, let route = row.route {
                            let fleet = model.metadata.vehicles(routeID: route.id, direction: row.stop.direction, allVariants: true, in: model.snapshot.vehicles)
                            let group = RouteBoardingVehicles(stop: row.stop, vehicles: fleet, metadata: model.metadata, at: timeline.date)
                            ForEach(Array(group.approaching.prefix(2))) { approach in
                                Button {
                                    model.selectRoute(route, direction: row.stop.direction, boardingStopID: row.stop.id)
                                    model.selectVehicle(approach.vehicle)
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(approach.vehicle.plate).monospaced().fontWeight(.semibold)
                                        Spacer(minLength: 4)
                                        let estimate = model.arrivalDisplay(approach.vehicle, stopID: row.stop.id, at: timeline.date)
                                        Text(estimate.prediction != nil ? model.approachLabel(estimate, routeID: route.parentID, stopID: row.stop.id, at: timeline.date) : AppText.text("時間待確認")).monospacedDigit()
                                        Image(systemName: "scope").foregroundStyle(MapChrome.secondaryText)
                                    }.font(.caption).frame(minHeight: 30).padding(.horizontal, 10).mapLabelSurface()
                                }.buttonStyle(PhonePressStyle()).accessibilityIdentifier("map-station-bus-" + approach.vehicle.plate)
                            }
                        }
                        HStack(spacing: 12) {
                            Button(action: showDetails) {
                                Label(station.mode == .bus ? AppText.text("到站車輛") : AppText.text(station.mode == .ferry ? "下一班船" : "下一班列車"), systemImage: station.mode == .bus ? "bus" : station.mode.symbol).font(.caption.weight(.medium)).padding(.horizontal, 9).frame(minHeight: 36)
                            }.buttonStyle(PhonePressStyle()).phoneGlass(in: Capsule()).accessibilityIdentifier("map-station-details")
                            Button { model.startStationWalk(station) } label: {
                                Label(AppText.text("步行"), systemImage: "figure.walk").font(.caption.weight(.medium)).padding(.horizontal, 9).frame(minHeight: 36)
                            }.buttonStyle(PhonePressStyle()).phoneGlass(in: Capsule()).accessibilityIdentifier("map-station-walk")
                        }
                    }
                }.accessibilityElement(children: .contain).accessibilityIdentifier("map-station-inline-label")
            }
        } else if let bus = model.selectedVehicle {
            HStack(spacing: 8) {
                let route = model.metadata.route(bus.routeID)
                RouteBadge(name: route?.localizedName ?? bus.localizedRouteName, tintName: route?.name ?? bus.routeName, compact: true)
                Text(bus.plate).font(.subheadline.weight(.semibold)).monospaced()
                // An icon-only control on a moving map: the full 44-point target.
                Button(action: showDetails) { Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle()) }
                    .accessibilityLabel(AppText.text("車輛資訊"))
            }.padding(.horizontal, 12).readableMapSurface().fixedSize()
        } else if model.showsLiveTrains, let id = model.selectedTrainID, let report = model.metroTrain(id) {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let metro = model.metadata.metro
                if let state = report.state(network: metro, at: timeline.date),
                   let pattern = metro.pattern(report.patternID, direction: report.direction),
                   let line = metro.line(pattern.lineID) {
                    // Standing at a platform shows that station; moving shows the next stop and its time.
                    let stationIndex = state.atPlatform ? state.previousIndex : state.nextIndex
                    let station = metro.station(pattern.stationIDs[stationIndex])
                    let terminus = metro.station(report.destinationStationID)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            RouteBadge(name: line.code, tintName: line.name, compact: true)
                            Text(report.isEstimated ? AppText.text("往 %@", terminus.map { AppLanguage.current == .english ? $0.englishName : $0.name } ?? "") : report.id)
                                .font(.caption.weight(.semibold)).lineLimit(1)
                            Spacer(minLength: 2)
                            // One button starts and stops the chase camera; following shows as a filled chip.
                            Button {
                                if model.followingTrain { model.followingTrain = false } else { model.metroRevisionForSelection() }
                                Haptics.toggle(model.followingTrain)
                            } label: {
                                Image(systemName: "scope").font(.subheadline.weight(.semibold))
                                    .foregroundStyle(model.followingTrain ? Color.white : Color.primary)
                                    .frame(width: 32, height: 32)
                                    .background(model.followingTrain ? Color.accentFill : Color(uiColor: .tertiarySystemFill), in: Circle())
                                    .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: model.followingTrain)
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            .accessibilityLabel(model.followingTrain ? AppText.text("停止跟隨") : AppText.text("跟隨列車"))
                            .accessibilityIdentifier("map-metro-train-follow")
                        }
                        if let station {
                            HStack {
                                Text((state.holding ? AppText.text("約在 · ") : state.atPlatform ? AppText.text("停靠 · ") : AppText.text("下一站 · ")) + (AppLanguage.current == .english ? station.englishName : station.name))
                                    .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                                Spacer(minLength:4)
                                if !state.atPlatform && !state.holding {
                                    let countdown = MetroCountdown.label(max(0, Int(state.secondsToNext.rounded())))
                                    Text(countdown).font(.subheadline).monospacedDigit()
                                        .liveNumericText(countdown, countsDown: true)
                                }
                            }
                            if AppLanguage.current == .english { Text(station.name).font(.caption).foregroundStyle(.secondary) }
                        }
                        // A held train has missed its expected sighting: say so rather than implying it is tracked.
                        Text(report.isEstimated ? (state.holding ? AppText.text("等待下一筆進站紀錄") : AppText.text("依進站紀錄推估位置")) : AppText.text("官方列車訊號 · 位置為估計"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }.mapLabelSurface().animation(reduceMotion ? nil : .smooth(duration: 0.3), value: stationIndex)
                    .accessibilityElement(children:.contain).accessibilityIdentifier("map-metro-train-label")
                }
            }
        } else if let train = model.scheduledTrain(model.selectedTrainID) {
            ScheduledTrainLabel(model: model, running: train)
        }
    }
}

/// A train drawn from published times: which one, its next stop, and that nobody reports where it really is.
private struct ScheduledTrainLabel: View {
    @ObservedObject var model: TransitAppModel
    let running: RunningTrain
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }
    private func name(_ id: String) -> String {
        if let station = model.railways.rail.station(id) { return station.localizedName }
        return model.railways.metro.station(id).map { AppLanguage.current == .english ? $0.englishName : $0.name } ?? ""
    }
    /// 「準點」, or by how much it is not.
    private static func punctuality(_ seconds: Double) -> String {
        let minutes = Int((abs(seconds) / 60).rounded())
        if minutes < 2 { return AppText.text("即時位置 · 準點") }
        return seconds > 0 ? AppText.text("即時位置 · 晚約 %@ 分", minutes) : AppText.text("即時位置 · 早約 %@ 分", minutes)
    }
    private var destination: String {
        let train = running.train
        // A circle line is told by the way round it runs.
        if train.kind == nil, let pattern = model.railways.metro.patterns.first(where: { $0.lineID == train.lineID && $0.direction == train.direction }), let sign = pattern.headsign {
            return AppLanguage.current == .english ? pattern.englishHeadsign ?? sign : sign
        }
        return AppText.text("往 %@", name(train.stops.last?.stationID ?? ""))
    }
    var body: some View {
        let train = running.train
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if let position = running.position(at: ScheduleClock.now) {
                let stationIndex = position.atPlatform ? position.previousIndex : position.nextIndex
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        if let kind = train.kind {
                            RouteBadge(name: kind.localizedName + " " + train.number, tintName: kind.name + " " + train.number, compact: true)
                        } else if let line = model.railways.metro.line(train.lineID) {
                            RouteBadge(name: line.code, tintName: line.name, compact: true)
                        }
                        Text(destination).font(.caption.weight(.semibold)).lineLimit(1)
                        Spacer(minLength: 2)
                        Button {
                            if model.followingTrain { model.followingTrain = false } else { model.followScheduledTrain(train.id) }
                            Haptics.toggle(model.followingTrain)
                        } label: {
                            Image(systemName: "scope").font(.subheadline.weight(.semibold))
                                .foregroundStyle(model.followingTrain ? Color.white : Color.primary)
                                .frame(width: 32, height: 32)
                                .background(model.followingTrain ? Color.accentFill : Color(uiColor: .tertiarySystemFill), in: Circle())
                                .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: model.followingTrain)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .accessibilityLabel(model.followingTrain ? AppText.text("停止跟隨") : AppText.text("跟隨列車"))
                        .accessibilityIdentifier("map-scheduled-train-follow")
                    }
                    HStack {
                        Text((position.atPlatform ? AppText.text("停靠 · ") : AppText.text("下一站 · ")) + name(train.stops[stationIndex].stationID))
                            .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                        Spacer(minLength: 4)
                        if !position.atPlatform {
                            // Published to the minute, so counted in minutes.
                            let countdown = position.secondsToNext < 60 ? AppText.text("即將到站") : AppText.minutes(Int((position.secondsToNext / 60).rounded(.up)))
                            Text(countdown).font(.subheadline).monospacedDigit().liveNumericText(countdown, countsDown: true)
                        }
                    }
                    if let news = running.news, news.fresh(at: ScheduleClock.now) {
                        HStack(spacing: 8) {
                            let note = train.kind != nil ? TransitAppModel.trainNote(delay: max(0, Int(news.lag.to / 60))) : Self.punctuality(news.lag.to)
                            Label(note, systemImage: "dot.radiowaves.left.and.right").labelStyle(.titleAndIcon).foregroundStyle(.secondary)
                                .accessibilityElement(children: .ignore).accessibilityLabel(note).accessibilityIdentifier("map-train-live")
                            Spacer(minLength: 4)
                            CrowdingCars(cars: news.crowding)
                        }.font(.caption2)
                    } else { Text(train.kind != nil ? AppText.text("時刻表時間，未含誤點")
                         : train.basis == .timetable ? AppText.text("依公告時刻推算，非即時位置") : AppText.text("依公告班距推算，非即時位置"))
                        .font(.caption2).foregroundStyle(.secondary) }
                }.mapLabelSurface().animation(reduceMotion ? nil : .smooth(duration: 0.3), value: stationIndex)
                .accessibilityElement(children: .contain).accessibilityIdentifier("map-scheduled-train-label")
            }
        }
    }
}

/// How full each car is: a little train, its cars in the operator's colours and filled as far as they are full.
struct CrowdingCars: View {
    let cars: [CarCrowding]
    var height = 11.0
    private static func color(_ value: CarCrowding) -> Color {
        switch value { case .roomy: .green; case .some: .yellow; case .busy: .orange; case .packed: .red }
    }
    private static func word(_ value: CarCrowding) -> String {
        switch value { case .roomy: AppText.text("寬鬆"); case .some: AppText.text("普通"); case .busy: AppText.text("較擠"); case .packed: AppText.text("很擠") }
    }
    var body: some View {
        if !cars.isEmpty {
            HStack(spacing: 4) {
                HStack(spacing: 1.5) {
                    ForEach(cars.indices, id: \.self) { index in
                        let shape = RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        shape.fill(Self.color(cars[index]).opacity(0.25)).frame(width: height * 1.7, height: height)
                            .overlay(alignment: .bottom) { Self.color(cars[index]).frame(height: height * Double(cars[index].rawValue + 1) / 4) }
                            .clipShape(shape).overlay { shape.stroke(Self.color(cars[index]), lineWidth: 1) }
                    }
                }
                // Told in words by the fullest car, so that nobody has to know the colours.
                if let fullest = cars.max(by: { $0.rawValue < $1.rawValue }) { Text(Self.word(fullest)).fixedSize() }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(AppText.text("車廂擁擠程度：%@", cars.map(Self.word).joined(separator: AppLanguage.current == .english ? ", " : "、")))
            .accessibilityIdentifier("train-crowding")
        }
    }
}

private struct MapLabelSurface: ViewModifier {
    @Environment(\.liveSettings) private var live
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let shape = live.shape(.label)
        content.foregroundStyle(Color(uiColor: .label)).padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color(uiColor: .secondarySystemBackground).opacity(0.92), in: shape)
            .phoneGlass(in: shape)
            .overlay { shape.stroke(Color.primary.opacity(scheme == .dark ? 0.22 : 0.12), lineWidth: 0.75) }
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.18), radius: 8, y: 3)
    }
}
private extension View {
    func mapLabelSurface() -> some View { modifier(MapLabelSurface()) }
}

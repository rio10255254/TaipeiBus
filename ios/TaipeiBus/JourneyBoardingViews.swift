import MapKit
import SwiftUI
import TransitCore

// The vehicles coming to the boarding stop, and the stops ahead once aboard.

/// A flat boarding display shared by the sheet and the edge of the map.
struct JourneyBoardingView: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            JourneyBoardingContent(model: model, ride: ride, date: timeline.date)
        }
    }
}

private struct JourneyBoardingContent: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    let date: Date
    private var guide: BoardingGuide { BoardingGuide(ride: ride, metadata: model.metadata, snapshot: model.snapshot, at: date) }
    var body: some View {
        if let run = ride.train {
            TrainBoardingRows(model: model, ride: ride, run: run, date: date)
        } else if ride.route.mode != .bus {
            if dynamicTypeSize.isAccessibilitySize { MetroBoardingRows(model: model, ride: ride, date: date, showsSource: false) }
            else { MetroApproachLine(model: model, ride: ride, date: date) }
        } else {
        // Nine points: what the button under the line borrows upwards for the finger, so it never covers a bus.
        VStack(alignment: .leading, spacing: dynamicTypeSize.isAccessibilitySize ? 4 : 9) {
            if !guide.approaches.isEmpty {
                if dynamicTypeSize.isAccessibilitySize {
                    // Three buses at these sizes pushed the card over the instruction banner.
                    if let nearest = guide.approaches.first { BoardingVehicleRow(model: model, ride: ride, approach: nearest, date: date) }
                } else {
                    BusApproachLine(model: model, ride: ride, approaches: Array(guide.approaches.prefix(3)), date: date)
                }
            }
            HStack(spacing: 8) {
                detail
                Spacer(minLength: 4)
                Button {
#if DEBUG
                    model.recordMapTap("show-arrivals")
#endif
                    // A presentation SwiftUI drops (another sheet still settling) would leave the flag on
                    // and this button dead; clear it first so every tap presents the list.
                    if model.showingArrivingVehicles {
                        model.showingArrivingVehicles = false
                        DispatchQueue.main.async { model.showingArrivingVehicles = true }
                    } else {
                        model.showingArrivingVehicles = true
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(AppText.text("到站車輛")).fixedSize()
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                    }.liveFont(.footnote, weight: .semibold).foregroundStyle(MapChrome.secondaryText).frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(PhonePressStyle()).accessibilityIdentifier("journey-all-vehicles")
                    // The finger gets 44 points; the card is only as tall as the words.
                    .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 0 : -9)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    /// One line about the bus the rider chose, or else the next one: its plate, and where it is now.
    @ViewBuilder private var detail: some View {
        if let bus = model.selectedVehicle, model.metadata.canServe(ride, vehicle: bus),
           !guide.approaches.contains(where: { $0.id == bus.id }) {
            let passed = model.metadata.journey(routeID: bus.routeID, direction: bus.direction)?
                .progress(stopID: ride.boarding.id, vehicle: bus, at: date).map { $0.distance < -20 } ?? false
            line(bus.plate + (passed ? AppText.text(" · 已離開上車站") : AppText.text(" · 位置更新中")))
        } else if guide.approaches.isEmpty {
            let next = guide.nextBusWithoutPosition ? live.text("下一班") + " " + guide.arrivalShortLabel : live.text(guide.emptyPositionLabel)
            Text(next).liveFont(.subheadline, weight: guide.nextBusWithoutPosition ? .semibold : .regular).monospacedDigit()
                .foregroundStyle(guide.nextBusWithoutPosition ? Color.primary : MapChrome.secondaryText)
                .lineLimit(2).minimumScaleFactor(0.8).liveNumericText(next, countsDown: true)
                .accessibilityIdentifier("boarding-next-bus-without-position")
        } else if !dynamicTypeSize.isAccessibilitySize, let shown = guide.approaches.first(where: { $0.id == model.selectedVehicleID }) ?? guide.approaches.first {
            let ahead = model.metadata.journey(routeID: shown.vehicle.routeID, direction: shown.vehicle.direction)?
                .upcoming(vehicle: shown.vehicle, at: date).first { !$0.stop.isMarker }?.stop.localizedName
            line(shown.vehicle.plate + (ahead.map { " · " + AppText.text("前方 · ") + $0 } ?? ""))
        }
    }
    private func line(_ text: String) -> some View {
        Text(text).liveFont(.footnote).foregroundStyle(MapChrome.secondaryText).lineLimit(1).minimumScaleFactor(0.8)
    }
}

/// The buses on their way, on one line that ends at the rider's stop. A tap on a bus follows it on the map.
private struct BusApproachLine: View {
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    let approaches: [VehicleApproach]
    let date: Date
    var body: some View {
        // Tens of metres: the line moves with each new reading, not with every second in between.
        let metres: [Double?] = approaches.map { approach in
            guard let distance = approach.alongDistance else { return nil }
            return (distance / 25).rounded() * 25
        }
        ApproachLine(tint: RouteTint.accent(for: ride.route.name), metres: metres, order: approaches.map(\.id)) {
            ForEach(approaches) { approach in button(approach, leading: approach.id == approaches.first?.id) }
        }
    }
    private func button(_ approach: VehicleApproach, leading: Bool) -> some View {
        let selected = model.selectedVehicleID == approach.id, following = selected && model.following
        let arrival: String = model.arrivalDisplay(approach.vehicle, stopID: ride.boarding.id, at: date).label
        let state: String = following ? AppText.text("追蹤中") : selected ? AppText.text("已選擇") : ""
        let hint: String = following ? AppText.text("停止追蹤") : AppText.text("點一下追蹤這輛公車")
        return Button {
            if following { model.following = false; Haptics.toggle(false) } else { model.trackApproachingVehicle(approach.vehicle) }
        } label: {
            // Without news of the buses the first of them says so; three times the same words say no more.
            ApproachStop(symbol: ride.route.mode.symbol, tint: RouteTint.accent(for: ride.route.name),
                         text: !leading && arrival == AppText.text("位置更新中") ? "" : arrival, leading: leading, followed: following)
        }.buttonStyle(PhonePressStyle())
            .accessibilityLabel(approach.vehicle.plate + "，" + arrival).accessibilityHint(hint).accessibilityValue(state)
            .accessibilityIdentifier("boarding-vehicle-" + approach.vehicle.plate)
    }
}
/// One vehicle on the line, with its time underneath.
private struct ApproachStop: View {
    let symbol: String
    let tint: Color
    let text: String
    let leading: Bool
    var followed = false
    var body: some View {
        VStack(spacing: 1) {
            TripVehicle(symbol: symbol, tint: tint, leading: leading, followed: followed)
            Text(text).liveFont(.subheadline, weight: leading || followed ? .bold : .medium, design: .rounded).monospacedDigit()
                .foregroundStyle(leading || followed ? Color.primary : MapChrome.secondaryText)
                .lineLimit(1).minimumScaleFactor(0.7).liveNumericText(text, countsDown: true)
        }.padding(.horizontal, 3).frame(maxWidth: .infinity, minHeight: 62, alignment: .top).contentShape(Rectangle())
    }
}
private struct ApproachLine<Vehicles: View>: View {
    let tint: Color
    let metres: [Double?]
    let order: [String]
    @ViewBuilder let vehicles: Vehicles
    var body: some View {
        ApproachLayout(metres: metres) {
            vehicles
            VStack(spacing: 1) {
                Image(systemName: "figure.wave").font(.system(size: 13, weight: .bold)).foregroundStyle(tint)
                    .frame(width: 30, height: 30).background(Color(uiColor: .systemBackground), in: Circle())
                    .overlay(Circle().strokeBorder(tint, lineWidth: 3)).frame(height: 42)
                // 「Boarding stop」 is cut to 「Boarding…」 in the width of one symbol.
                Text(AppText.text(AppLanguage.current == .english ? "上車" : "上車站")).liveFont(.caption, weight: .medium).foregroundStyle(MapChrome.secondaryText).lineLimit(1).minimumScaleFactor(0.7)
            }.accessibilityHidden(true)
        }
        // The road goes on behind the last bus, so the line fades out instead of ending there.
        .background(alignment: .top) {
            LinearGradient(colors: [tint.opacity(0), tint.opacity(0.55), tint], startPoint: .leading, endPoint: .trailing)
                .frame(height: 5).clipShape(Capsule()).padding(.trailing, 26).padding(.top, 18.5).accessibilityHidden(true)
        }
        // Once on board the same line goes on as the way to the stop to get off at.
        .smoothChanges(metres).smoothChanges(order).tripStageMatch("dock-line")
    }
}

/// The officially timed next bus, listed even before its GPS appears on the route.
private struct NextBusRow: View {
    @Environment(\.liveSettings) private var live
    let guide: BoardingGuide
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "bus.fill").liveFont(.subheadline, weight: .semibold).foregroundStyle(MapChrome.secondaryText)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(live.text("下一班")).liveFont(.body, weight: .semibold)
                Text(live.text(guide.emptyPositionLabel)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(2)
            }
            Spacer(minLength: 8)
            Text(guide.arrivalShortLabel).liveFont(.body, weight: .bold).monospacedDigit()
                .liveNumericText(guide.arrivalShortLabel, countsDown: true)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .accessibilityElement(children: .combine).accessibilityIdentifier("boarding-next-bus-without-position")
    }
}

struct VehicleArrivalsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let guide = BoardingGuide(ride: ride, metadata: model.metadata, snapshot: model.snapshot, at: timeline.date)
                List {
                    Section {
                        HStack { BilingualName(ride.boarding); Spacer(); Text(guide.arrivalShortLabel).bold().monospacedDigit().liveNumericText(guide.arrivalShortLabel, countsDown: true) }
                    } header: { Text(AppText.text("官方下一班")) }
                    Section {
                        if guide.nextBusWithoutPosition { NextBusRow(guide: guide) }
                        else if guide.approaches.isEmpty { Text(live.text(guide.emptyPositionLabel)).foregroundStyle(MapChrome.secondaryText) }
                        ForEach(guide.approaches) { approach in
                            VStack(alignment: .leading, spacing: 3) {
                                BoardingVehicleRow(model: model, ride: ride, approach: approach, date: timeline.date)
                                // Explained for the bus being followed; under every bus it was the same line over and over.
                                if model.selectedVehicleID == approach.id {
                                let display = model.arrivalDisplay(approach.vehicle, stopID: ride.boarding.id, at: timeline.date)
                                DisclosureGroup(AppText.text("到站時間說明")) {
                                    Text(display.positionLabel)
                                    if let prediction = display.prediction { Text(prediction.rangeLabel) }
                                    Text(display.explanation)
                                    Text(AppText.text("車輛位置更新於 ") + approach.vehicle.observedAt.formatted(date: .omitted, time: .standard))
                                }.liveFont(.footnote).foregroundStyle(MapChrome.secondaryText).padding(.horizontal, 14)
                                }
                            }
                        }
                    } header: { Text(AppText.text("%@ · 已發車車輛", ride.route.localizedName)) } footer: {
                        Text(AppText.text("倒數以官方下一班到站時間為準。個別車輛的資料足夠時才顯示分鐘數，否則顯示位置與站數。")).sectionNote()
                    }
                }.listStyle(.insetGrouped)
            }
            .navigationTitle(AppText.text("到站車輛")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button { dismiss() } label: { BarGlyph(symbol: "xmark") }.accessibilityLabel(AppText.text("關閉")).accessibilityIdentifier("journey-vehicles-done") } }
        }.presentationDetents([.large])
    }
}

private struct BoardingVehicleRow: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    let approach: VehicleApproach
    let date: Date
    private var selected: Bool { model.selectedVehicleID == approach.id }
    private var tracking: Bool { selected && model.following }
    private var nextStop: String? {
        model.metadata.journey(routeID: approach.vehicle.routeID, direction: approach.vehicle.direction)?
            .upcoming(vehicle: approach.vehicle, at: date).first { !$0.stop.isMarker }?.stop.localizedName
    }
    var body: some View {
        Button {
            if tracking { model.following = false; Haptics.toggle(false) }
            else { model.trackApproachingVehicle(approach.vehicle) }
        } label: {
            let large = dynamicTypeSize.isAccessibilitySize
            (large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(approach.vehicle.plate).liveFont(.subheadline, weight: .semibold).monospaced().lineLimit(1).minimumScaleFactor(0.7)
                    if selected { Text(nextStop.map { AppText.text("前方 · ") + $0 } ?? AppText.text("位置待確認")).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(large ? 2 : 1) }
                }
                if !large { Spacer(minLength: 4) }
                HStack(spacing: 12) {
                    let arrival = model.arrivalDisplay(approach.vehicle, stopID: ride.boarding.id, at: date).label
                    Text(arrival)
                        .liveFont(.subheadline, weight: .semibold, design: .rounded).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                        .liveNumericText(arrival, countsDown: true)
                    if large { Spacer(minLength: 4) }
                    // Drawn as icon and text: inside a List row an automatic Label kept only the icon.
                    HStack(spacing: 4) {
                        Image(systemName: "scope").liveFont(tracking ? .caption : .body, weight: .semibold)
                        if tracking { Text(AppText.text("追蹤中")).lineLimit(1).fixedSize() }
                    }.liveFont(.caption, weight: .semibold)
                        .foregroundStyle(tracking ? Color.white : MapChrome.secondaryText)
                        .padding(.horizontal, tracking ? 10 : 0).frame(minWidth: 32, minHeight: 32)
                        .background(tracking ? Color(accentFill: live.appearance.accentColor) : Color(uiColor: .tertiarySystemFill), in: Capsule())
                        .symbolBounce(tracking)
                        .smoothChanges(tracking)
                }
                // The time is what the rider waits for: the plate and the next stop give way first (a
                // followed bus's "~1 min" was cut to "~1…" beside the wider 追蹤中 pill).
                .layoutPriority(1)
            }.frame(minHeight: 48).padding(.vertical, 2 * CGFloat(live.appearance.spacingScale)).padding(.horizontal, 14).contentShape(Rectangle())
        }.buttonStyle(PhonePressStyle()).foregroundStyle(.primary).accessibilityHint(tracking ? AppText.text("停止追蹤") : AppText.text("點一下追蹤這輛公車"))
            .accessibilityValue(tracking ? AppText.text("追蹤中") : selected ? AppText.text("已選擇") : "")
            .accessibilityIdentifier("boarding-vehicle-" + approach.vehicle.plate)
    }
}

struct OnboardSummary: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    let date: Date
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if ride.route.mode != .bus {
                MetroOnboardSummary(model: model, ride: ride, date: date)
            } else {
                let bus = model.onboardVehicle(for: ride)
                let journey = bus.flatMap { model.metadata.journey(routeID:$0.routeID,direction:$0.direction) }
                let next = model.onboardStops(for: ride, at: date).first
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(next.map { AppText.text("下一站 · ") + $0.localizedName } ?? AppText.text("位置更新中")).lineLimit(2)
                        if live.language == .english, let next { Text(next.name).liveFont(.caption).foregroundStyle(MapChrome.secondaryText) }
                    }
                    Spacer()
                    if let next {
                        VStack(alignment: .trailing, spacing: 2) {
                            let nextTime = model.onboardStopTimeLabel(ride, stopID: next.id, at: date)
                            Text(nextTime).lineLimit(2).minimumScaleFactor(0.75).liveNumericText(nextTime, countsDown: true)
                            Text(AppText.remainingStops(1)).liveFont(.caption)
                        }.monospacedDigit().frame(width: live.language == .english ? 115 : 110, alignment: .trailing)
                    }
                }.liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).accessibilityElement(children: .combine).accessibilityIdentifier("journey-next-stop")
                let progress = bus.flatMap { journey?.progress(stopID:ride.alighting.id,vehicle:$0,at:date) }
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text((progress?.distance ?? 0) < -20 ? AppText.text("已通過「%@」", ride.alighting.localizedName) : AppText.text("在「%@」下車", ride.alighting.localizedName))
                            .liveFont(.title3, weight: .bold).lineLimit(2)
                        if live.language == .english { Text(ride.alighting.name).liveFont(.caption).foregroundStyle(MapChrome.secondaryText) }
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 2) {
                        let alighting = model.onboardStopTimeLabel(ride, stopID: ride.alighting.id, at: date)
                        Text(alighting)
                            .liveFont(.title3, weight: .bold).monospacedDigit().lineLimit(2).minimumScaleFactor(0.75)
                            .liveNumericText(alighting, countsDown: true)
                            .frame(maxWidth: live.language == .english ? 115 : 110, alignment: .trailing)
                        if let count = model.onboardStops(for: ride, at: date).firstIndex(where: { $0.id == ride.alighting.id }) {
                            Text(AppText.remainingStops(count + 1)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                        }
                    }
                }.accessibilityElement(children: .combine).accessibilityIdentifier("journey-alighting-time")
            }
        }
    }
}

struct OnboardStopsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let stops = ride.route.mode == .bus ? model.onboardStops(for: ride, at: timeline.date) : model.metroRemaining(ride, at: timeline.date).stops
                List {
                    Section {
                        if ride.route.mode != .bus {
                            Text(ride.train != nil ? model.metroWaitSource(ride, at: timeline.date) : AppText.text("依站間車程估計 · 到站請確認站名")).foregroundStyle(MapChrome.secondaryText)
                        } else if let plate = model.onboardPlate(for: ride) {
                            Text(plate).monospaced().bold().accessibilityIdentifier("onboard-confirmed-plate")
                            Text(model.onboardPositionSource(ride,at:timeline.date)).foregroundStyle(MapChrome.secondaryText)
                        } else { Text(model.onboardPositionSource(ride,at:timeline.date)).foregroundStyle(MapChrome.secondaryText) }
                    } header: { Text(ride.route.localizedName + AppText.text(" · 往 ") + ride.route.localizedDestination(direction: ride.direction)) }
                    Section {
                        // One row for the whole line: a list leaves space between rows, which cut the line at every stop.
                        VStack(spacing: 0) {
                        ForEach(Array(stops.enumerated()), id: \.element.id) { index, stop in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    BilingualName(stop).liveFont(.subheadline, weight: stop.id == ride.alighting.id ? .bold : .regular)
                                    if stop.id == ride.alighting.id { Text(AppText.text("在這裡下車")).liveFont(.caption).foregroundStyle(MapChrome.caution) }
                                }
                                Spacer(minLength: 4)
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(ride.route.mode != .bus ? model.metroStopLabel(ride, stop: stop, at: timeline.date) : model.onboardStopTimeLabel(ride, stopID:stop.id,at:timeline.date))
                                        .liveFont(.subheadline, weight: .semibold).monospacedDigit().lineLimit(2)
                                    // The rows are the stops; only the one to get off at needs the count.
                                    if stop.id == ride.alighting.id { Text(AppText.remainingStops(index + 1)).liveFont(.footnote).foregroundStyle(MapChrome.secondaryText) }
                                }.frame(maxWidth: live.language == .english ? 115 : 110, alignment: .trailing)
                            }.padding(.leading, TripRail.width + 10).padding(.vertical, 6).frame(minHeight: 48)
                                .background(alignment: .leading) {
                                    StopRail(tint: RouteTint.accent(for: ride.route.name), first: index == 0, last: index == stops.count - 1,
                                             marked: stop.id == ride.alighting.id, bus: index == 0, symbol: ride.route.mode.symbol)
                                }
                                .accessibilityIdentifier("onboard-stop-" + stop.id)
                        }
                        }.listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    } header: { Text(AppText.text("這輛車的沿途預估")) }
                }.listStyle(.insetGrouped)
            }
            .navigationTitle(ride.route.mode == .bus ? AppText.text("沿途站牌") : AppText.text("沿線車站")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button { dismiss() } label: { BarGlyph(symbol: "xmark") }.accessibilityLabel(AppText.text("關閉")).accessibilityIdentifier("journey-stops-done") } }
        }.presentationDetents([.large])
    }
}

struct BoardedVehiclePicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    @State private var showingScanner = false
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { showingScanner = true } label: {
                        Label(AppText.text("掃描車牌"), systemImage: "camera")
                    }.accessibilityIdentifier("boarding-scan-plate")
                }
                Section {
                    let vehicles = BoardingGuide.vehicles(ride: ride, metadata: model.metadata, snapshot: model.snapshot, at: Date(), approachingOnly: false)
                    if vehicles.isEmpty { Text(AppText.text("暫無車輛位置，稍後再選擇")).foregroundStyle(MapChrome.secondaryText) }
                    ForEach(vehicles) { approach in
                        Button {
                            Haptics.selection(); model.confirmBoardedVehicle(approach.vehicle, ride: ride); dismiss()
                        } label: {
                            HStack {
                                Text(approach.vehicle.plate).monospaced().foregroundStyle(Color.primary)
                                Spacer()
                                if model.onboardPlate(for: ride) == approach.vehicle.plate { Image(systemName: "checkmark") }
                            }.frame(minHeight: 40)
                        }.accessibilityIdentifier("onboard-choose-" + approach.vehicle.plate)
                    }
                } header: { Text(ride.route.localizedName + AppText.text(" · 往 ") + ride.route.localizedDestination(direction: ride.direction)) } footer: { Text(AppText.text("依車內或車身顯示的車牌選擇。")).sectionNote() }
            }.navigationTitle(AppText.text("搭乘車牌")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(AppText.text("取消")) { dismiss() } } }
        }.presentationDetents([.medium, .large])
            .modifier(OpaqueSheet())
            .sheet(isPresented: $showingScanner) {
                BoardingPlateScanner(model: model, ride: ride) { bus in
                    Haptics.selection(); model.confirmBoardedVehicle(bus, ride: ride)
                    showingScanner = false; dismiss()
                }
            }
    }
}

struct MetroBoardingRows: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    let date: Date
    /// During navigation the banner already states the next train's time and where it comes from.
    var showsSource = true
    private var arrivals: [MetroArrival] {
        (model.metroRealtime?.arrivals ?? []).filter { $0.stationID == ride.boarding.stationID && $0.remaining(at: date) != nil && model.metadata.metro.canServe(ride, patternID: $0.patternID, direction: $0.direction, destinationStationID: $0.destinationStationID) }
            .sorted { ($0.remaining(at: date) ?? .max) < ($1.remaining(at: date) ?? .max) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if arrivals.isEmpty {
                let next = model.nextTrackedTrain(routeID: ride.route.id, direction: ride.direction, boardingStationID: ride.boarding.stationID,
                                                  alightingStationID: ride.alighting.stationID, at: date)
                if showsSource || next != nil { HStack {
                    Image(systemName: "tram.fill").foregroundStyle(MapChrome.secondaryText)
                    Text(AppText.text(ride.route.mode == .ferry ? "下一班船" : "下一班列車")).liveFont(.subheadline, weight: .semibold)
                    Spacer()
                    if showsSource {
                        let wait = model.metroWaitLabel(ride, at: date)
                        Text(wait).liveFont(.subheadline, weight: .bold).monospacedDigit().liveNumericText(wait, countsDown: true)
                    }
                    if let tracked = next {
                        Button { model.toggleTrainTracking(tracked.train.id); Haptics.toggle(model.isFollowingTrain(tracked.train.id)) } label: {
                            Label(model.isFollowingTrain(tracked.train.id) ? AppText.text("追蹤中") : AppText.text("追蹤"), systemImage: "scope")
                                .liveFont(.caption, weight: .semibold).lineLimit(1).fixedSize().padding(8).frame(minHeight: 44).smoothChanges(model.isFollowingTrain(tracked.train.id))
                        }.buttonStyle(MapActionStyle()).accessibilityIdentifier("metro-track-estimated")
                            .accessibilityHint(model.isFollowingTrain(tracked.train.id) ? AppText.text("停止追蹤") : "")
                    }
                } }
                let crowding = model.nextReportedTrain(ride, at: date)?.train.news?.crowding ?? []
                if showsSource || !crowding.isEmpty { HStack(spacing: 8) {
                    if showsSource, case let source = model.metroWaitSource(ride, at: date), !source.isEmpty { Text(source).foregroundStyle(MapChrome.secondaryText) }
                    Spacer(minLength: 4)
                    CrowdingCars(cars: crowding)
                }.liveFont(.caption) }
            } else {
                ForEach(Array(arrivals.prefix(3).enumerated()), id: \.offset) { index, arrival in
                    // The first one is the banner's own, unless the rider cannot be there for it; here it is only the button that follows it.
                    let repeated = index == 0 && !showsSource && model.reachableTrain(ride, at: date) == nil
                    if !repeated || arrival.trainID.map({ model.metroTrain($0) != nil }) == true { HStack {
                        Text(index == 0 ? AppText.text(ride.route.mode == .ferry ? "下一班船" : "下一班列車") : AppText.text("後續班次")).liveFont(.subheadline)
                        Spacer()
                        let countdown = MetroCountdown.label(arrival.remaining(at: date))
                        if !repeated { Text(countdown).liveFont(.subheadline, weight: .semibold).monospacedDigit().liveNumericText(countdown, countsDown: true) }
                        if let id = arrival.trainID, model.metroTrain(id) != nil {
                            Button { model.toggleTrainTracking(id); Haptics.toggle(model.isFollowingTrain(id)) } label: {
                                Label(model.isFollowingTrain(id) ? AppText.text("追蹤中") : AppText.text("追蹤"), systemImage: "scope")
                                    .liveFont(.caption, weight: .semibold).lineLimit(1).fixedSize().padding(8).frame(minHeight: 44).smoothChanges(model.isFollowingTrain(id))
                            }.buttonStyle(MapActionStyle()).accessibilityIdentifier("metro-track-arrival-" + id)
                                .accessibilityHint(model.isFollowingTrain(id) ? AppText.text("停止追蹤") : "")
                        }
                    } }
                }
                if showsSource { Text(AppText.text("官方到站時間")).liveFont(.caption).foregroundStyle(MapChrome.secondaryText) }
            }
        }.padding(.vertical, 6).accessibilityElement(children: .contain).accessibilityIdentifier("metro-boarding-arrivals")
    }
}

/// The next trains on the same line as the buses. One with a live position can be followed on the map.
private struct MetroApproachLine: View {
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    let date: Date
    private struct Coming: Identifiable {
        let id: String
        let train: String?
        let label: String
        let seconds: Double?
        let identifier: String
    }
    private var coming: [Coming] {
        let network = model.metadata.metro
        let due: [(arrival: MetroArrival, seconds: Int)] = (model.metroRealtime?.arrivals ?? []).compactMap { arrival in
            guard arrival.stationID == ride.boarding.stationID, let seconds = arrival.remaining(at: date),
                  network.canServe(ride, patternID: arrival.patternID, direction: arrival.direction, destinationStationID: arrival.destinationStationID) else { return nil }
            return (arrival, seconds)
        }
        let arrivals = due.sorted { $0.seconds < $1.seconds }.prefix(3)
        if arrivals.isEmpty {
            guard let next = model.nextTrackedTrain(routeID: ride.route.id, direction: ride.direction, boardingStationID: ride.boarding.stationID,
                                                    alightingStationID: ride.alighting.stationID, at: date) else { return [] }
            return [Coming(id: next.train.id, train: next.train.id, label: model.metroWaitLabel(ride, at: date), seconds: nil, identifier: "metro-track-estimated")]
        }
        return arrivals.enumerated().map { index, item in
            let known: String? = item.arrival.trainID
            let shown: String? = known.flatMap { model.metroTrain($0) == nil ? nil : $0 }
            let name: String = known ?? String(index)
            return Coming(id: name, train: shown, label: MetroCountdown.label(item.seconds), seconds: Double(item.seconds),
                          identifier: "metro-track-arrival-" + name)
        }
    }
    var body: some View {
        let trains = coming
        if !trains.isEmpty {
            // About as far as a train runs in that time.
            let metres: [Double?] = trains.map { train in
                guard let seconds = train.seconds else { return nil }
                return (seconds / 5).rounded() * 60
            }
            // The card above names the train the rider can reach; one that comes before they are there is not it.
            let ready = model.reachableTrain(ride, at: date) == nil ? 0 : model.planner.boardingRideIndex.flatMap { model.planner.secondsToPlatform(at: $0, date: date) } ?? 0
            let theirs = ready == 0 ? trains.first?.id : trains.first { ($0.seconds ?? 0) >= ready }?.id
            ApproachLine(tint: RouteTint.accent(for: ride.route.name), metres: metres, order: trains.map { $0.id }) {
                ForEach(trains) { train in button(train, first: train.id == trains.first?.id, leading: train.id == theirs) }
            }.accessibilityElement(children: .contain).accessibilityIdentifier("metro-boarding-arrivals")
        }
    }
    private func button(_ train: Coming, first: Bool, leading: Bool) -> some View {
        let followed: Bool = train.train.map { model.isFollowingTrain($0) } ?? false
        let hint: String = train.train == nil ? "" : followed ? AppText.text("停止追蹤") : AppText.text("追蹤")
        var spoken: String = first ? AppText.text(ride.route.mode == .ferry ? "下一班船" : "下一班列車") : AppText.text("後續班次")
        spoken += "，" + train.label
        if followed { spoken += "，" + AppText.text("追蹤中") }
        return Button {
            if let id = train.train { model.toggleTrainTracking(id); Haptics.toggle(model.isFollowingTrain(id)) }
        } label: {
            ApproachStop(symbol: ride.route.mode.symbol, tint: RouteTint.accent(for: ride.route.name), 
                         text: first && !leading ? AppText.text("下一班 %@", train.label) : train.label, leading: leading, followed: followed)
        }
        .buttonStyle(PhonePressStyle()).allowsHitTesting(train.train != nil)
        .accessibilityLabel(spoken).accessibilityHint(hint).accessibilityIdentifier(train.identifier)
    }
}

struct MetroOnboardSummary: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    let date: Date
    var compact = false
    var body: some View {
        let remaining = model.metroRemaining(ride, at: date)
        VStack(alignment: .leading, spacing: 6) {
            if !compact { HStack {
                Text(AppText.text("在「%@」下車", ride.alighting.localizedName)).liveFont(.title3, weight: .bold)
                Spacer()
                let minutes = max(0, Int(ceil(remaining.seconds / 60)))
                Text(AppText.minutes(minutes)).liveFont(.title3, weight: .bold).monospacedDigit()
                    .liveNumericText(minutes, countsDown: true)
            } }
            if !compact {
                HStack {
                    Text(remaining.stops.first.map { AppText.text("下一站 · ") + $0.localizedName } ?? AppText.text("準備下車"))
                    Spacer()
                    Text(AppText.remainingStops(remaining.stops.count))
                }.liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText)
            }
            // The banner above already names the next stop; here only how the position is known.
            Text(model.metroPositionLabel(remaining.source, detailed: !compact))
                .liveFont(compact ? .subheadline : .footnote).foregroundStyle(MapChrome.secondaryText)
        }.accessibilityElement(children: .contain).accessibilityIdentifier("metro-onboard-summary")
    }
}

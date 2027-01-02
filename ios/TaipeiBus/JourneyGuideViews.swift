import MapKit
import SwiftUI
import TransitCore

// The trip under way: the banner that says what to do now, and the card with the one next thing to press.

/// The waiting stage of the trip card, below the header the card keeps for every stage.
private struct JourneyWaitingStage: View {
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    var body: some View {
        if let option = planner.selected, let index = planner.boardingRideIndex {
            let ride = option.rides[index]
            VStack(alignment: .leading, spacing: 10) {
                // In the order it happens: the walk that is left, then the buses to catch.
                let leg = option.walks[index]
                if planner.leftCar == index { EmptyView() }
                else if index > 0 { DockLine(symbol: leg.internalTransfer ? "arrow.triangle.swap" : "figure.walk", text: leg.shortTimeLabel, spoken: leg.timeLabel) }
                else if planner.checkingWalks { ProgressView().controlSize(.small) }
                else if let duration = leg.duration, duration >= 30 {
                    DockLine(symbol: planner.legSymbol(at: index), text: planner.walkingStatus(at: index) ?? leg.timeLabel).accessibilityIdentifier("walking-live-status")
                }
                JourneyBoardingView(model: model, ride: ride)
                if ride.route.mode == .bus {
                    TimelineView(.together(15)) { timeline in
                        CompanionBusRow(model: model, planner: planner, ride: ride,
                            reach: planner.walksNext(at: index, date: timeline.date) ? leg.duration ?? 0 : 0, date: timeline.date)
                    }
                }
                JourneyWaitingActions(model: model, planner: planner, index: index) { model.boardCurrentRide() }
            }
        }
    }
}

/// A ride by car, from calling it until getting out: what is left, what comes after it, and the one next thing to press.
private struct JourneyCarStage: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var planner: JourneyPlannerModel
    let call: TaxiCall
    let index: Int
    /// Without a position nobody can tell when the car is there: the rider says it.
    let located: Bool
    @State private var showingDriver = false
    private var state: String {
        switch planner.carRide {
        case .notCalled: return call.facts(at: planner.clock(Date()))
        case .called: return AppText.text("等車來") + " · " + call.leg.timeLabel
        case .aboard: return planner.walkingStatus(at: index) ?? call.leg.timeLabel
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DockLine(symbol: planner.carRide == .called ? "hourglass" : "car.fill", text: state).accessibilityIdentifier("car-live-status")
            if planner.carRide == .called, let place = call.meetingPoint {
                DockLine(symbol: "mappin.and.ellipse", text: AppText.text("在 %@ 上車", place)).foregroundStyle(MapChrome.secondaryText)
            }
            if let next = planner.activeRide {
                DockLine(symbol: next.route.mode.symbol, text: AppText.text("接著搭 %@ · %@", next.route.localizedName, next.route.towardLabel(direction: next.direction)))
                    .foregroundStyle(MapChrome.secondaryText)
            }
            (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))) {
                if planner.carRide == .aboard {
                    Button { Haptics.selection(); showingDriver = true } label: {
                        Label(AppText.text("給司機看"), systemImage: "text.magnifyingglass").lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity, minHeight: 50)
                    }.buttonStyle(MapActionStyle()).tripStageMatch("dock-secondary").accessibilityIdentifier("car-show-driver")
                    Button { planner.leaveCar() } label: {
                        Text(planner.activeRide == nil ? AppText.text("已抵達") : AppText.text("已下車")).lineLimit(1).frame(maxWidth: .infinity, minHeight: 50)
                    }.buttonStyle(MapActionStyle(prominent: planner.drivingProgress?.arriving ?? !located)).tripStageMatch("dock-primary").accessibilityIdentifier("car-left")
                } else {
                    let called = planner.carRide == .called
                    TaxiCallButton(call: call, date: planner.clock(Date()), choices: called) {
                        Label(called ? AppText.text("叫車") : taxiCallTitle, systemImage: "car.fill").lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity, minHeight: 50)
                    }.buttonStyle(MapActionStyle(prominent: !called)).tripStageMatch("dock-secondary").accessibilityIdentifier("journey-call-taxi")
                    Button { planner.boardCar() } label: {
                        Text(AppText.text("已上車")).lineLimit(1).frame(maxWidth: .infinity, minHeight: 50)
                    }.buttonStyle(MapActionStyle(prominent: called)).tripStageMatch("dock-primary").accessibilityIdentifier("car-boarded")
                }
            }.liveFont(.body, weight: .semibold)
        }
        .smoothChanges(planner.carRide)
        .fullScreenCover(isPresented: $showingDriver) { DriverCard(call: call) }
    }
}

/// One fact of the trip in the card at the bottom: what to do as a symbol, how much of it is left in words.
private struct DockLine: View {
    let symbol: String
    let text: String
    var spoken: String? = nil
    var body: some View {
        // One text, with the symbol inside it, so it is read, wrapped and found as one.
        (Text(Image(systemName: symbol)) + Text("  " + text)).liveFont(.subheadline, weight: .semibold).monospacedDigit()
            .liveNumericText(text).fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(spoken ?? text)
    }
}

private struct JourneyDockHeader: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    let showJourney: () -> Void
    private var layout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
    }
    var body: some View {
        layout { heading; actions }
    }
    /// The time left and the arrival on one line, or each on its own: wrapped as one text,
    /// 「抵達」 alone was left on the second line. The time zone is named where the trip is chosen.
    @ViewBuilder private func summary(_ duration: JourneyDuration) -> some View {
        let total = planner.started ? duration.summaryLabel(remaining: true) : duration.label
        let label = total + " · " + duration.expectedArrivalLabel
        let spacious = dynamicTypeSize.isAccessibilitySize
        ViewThatFits(in: .horizontal) {
            summaryText(label, label: label).lineLimit(1)
            summaryText(total + "\n" + duration.expectedArrivalLabel, label: label).lineLimit(spacious ? nil : 2)
        }
    }
    private func summaryText(_ text: String, label: String) -> some View {
        Text(text).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
            .accessibilityLabel(label).accessibilityIdentifier("journey-total-duration")
            .liveNumericText(label)
    }
    private var heading: some View {
        VStack(alignment: .leading, spacing: 2) {
                Text(planner.destination?.localizedName ?? AppText.text("目的地")).liveFont(.headline, weight: .bold).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                // Once there, nothing remains to count down under the banner's 「已抵達」.
                if let option = planner.selected, !planner.arrived {
                    TimelineView(.together(15)) { timeline in
                        if let duration = model.journeyDuration(option, at: timeline.date) {
                            summary(duration)
                        }
                    }
                }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private var actions: some View {
        HStack(spacing: 10) {
            Button(action: showJourney) {
                Image(systemName: "list.bullet").liveFont(.body, weight: .semibold).frame(width: 48, height: 48)
            }
            .buttonStyle(MapActionStyle())
            .accessibilityLabel(live.text(planner.started ? "行程" : "路線"))
            .accessibilityIdentifier("journey-options")
            // What is seldom needed, and costly when pressed by mistake, waits one tap away behind one button.
            if !planner.arrived {
                Menu {
                    if planner.canUndoCar {
                        Button { planner.undoCar() } label: {
                            Label(planner.leftCar == nil ? AppText.text("還沒上車") : AppText.text("還沒下車"), systemImage: "arrow.uturn.backward")
                        }.accessibilityIdentifier("car-undo")
                    }
                    if planner.boardingRideIndex == nil, case .ride = planner.currentStep {
                        if let ride = planner.activeRide, let bus = model.onboardVehicle(for: ride) {
                            Button { model.trackApproachingVehicle(bus) } label: { Label(AppText.text("在地圖跟著這輛車"), systemImage: "scope") }
                        }
                        Button { model.returnToWaiting() } label: { Label(live.text("返回等車"), systemImage: "arrow.uturn.backward") }
                            .accessibilityIdentifier("journey-return-to-waiting")
                    }
                    Button(role: .destructive) { Haptics.ended(); model.finishJourney() } label: { Label(AppText.text("結束行程"), systemImage: "xmark.circle") }.tint(.red)
                        .accessibilityIdentifier("journey-end")
                } label: {
                    Image(systemName: "ellipsis").liveFont(.body, weight: .semibold).frame(width: 48, height: 48)
                }
                .menuStyle(.button).buttonStyle(MapActionStyle())
                .accessibilityLabel(AppText.text("更多行程選項"))
                .accessibilityIdentifier("journey-more")
            }
        }.frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, alignment: .trailing)
    }
}

private struct JourneyDockSurface: ViewModifier {
    @Environment(\.liveSettings) private var live
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// Where the card may not grow as tall as its content, the content scrolls inside it, its buttons in sight first.
    var maxHeight: CGFloat? = nil
    @State private var contentHeight: CGFloat = 0
    /// A line at the edge fades out; cut straight through, it read as a fault.
    private func scrolling(_ content: some View, within limit: CGFloat) -> some View {
        let height = contentHeight > 0 ? min(contentHeight, limit) : limit, edge = contentHeight > limit + 1 ? Color.clear : Color.black
        return ScrollView { content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 } }
            .scrollBounceBehavior(.basedOnSize).defaultScrollAnchor(.bottom)
            .frame(height: height)
            .mask {
                LinearGradient(stops: [.init(color: edge, location: 0), .init(color: .black, location: 16 / height),
                                       .init(color: .black, location: 1 - 12 / height), .init(color: edge, location: 1)], startPoint: .top, endPoint: .bottom)
            }
    }
    func body(content: Content) -> some View {
        let shape = live.shape(.card)
        let padded = content.padding(.horizontal, 16 * CGFloat(live.appearance.spacingScale)).padding(.top, 14)
            .padding(.bottom, 16)
        Group { if let maxHeight { scrolling(padded, within: maxHeight) } else { padded } }
            .background {
                if reduceTransparency || live.appearance.solidSurfaces { shape.fill(Color(uiColor: .secondarySystemBackground)) }
                else { shape.fill(.thickMaterial) }
            }
            .overlay { shape.strokeBorder(Color.primary.opacity(scheme == .dark ? 0.16 : 0.07), lineWidth: 0.6) }
            .shadow(color: .black.opacity(scheme == .dark ? 0.4 : 0.14), radius: 18, y: 6)
    }
}
extension View {
    func journeyDockSurface(maxHeight: CGFloat? = nil) -> some View { modifier(JourneyDockSurface(maxHeight: maxHeight)) }
}

private struct JourneyWaitingActions: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    let index: Int
    let board: () -> Void
    private var layout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
    }
    /// While walking is the next thing to do, it carries the prominent style; "已上車" takes it back at the stop.
    private var stillWalking: Bool { planner.walksNext(at: index, date: Date()) }
    var body: some View {
        VStack(spacing: 6) {
            layout {
                if planner.selected?.walks.indices.contains(index) == true, planner.selected?.walks[index].internalTransfer != true, planner.leftCar != index {
                let cycling = planner.selected?.walks[index].bike != nil
                Button { model.showWalkOnMap(index) } label: {
                    Label(planner.activeRide?.route.mode == .bus ? live.text(cycling ? "騎到站牌" : "走到站牌") : live.text(cycling ? "騎到車站" : "走到車站"),
                          systemImage: cycling ? "bicycle" : "figure.walk")
                        .liveFont(.body, weight: .semibold).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 50)
                }.buttonStyle(MapActionStyle(prominent: stillWalking)).tripStageMatch("dock-secondary")
                    .disabled(planner.selected?.verified != true || planner.selected?.walkIssue != nil)
                    .accessibilityHint(cycling ? AppText.text("在地圖查看騎乘路線") : AppText.text("在目前地圖查看步行路線"))
                    .accessibilityIdentifier("journey-walk-to-stop")
                }
                Button(action: board) {
                    Text(live.text("已上車")).liveFont(.body, weight: .bold).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 50)
                }.buttonStyle(MapActionStyle(prominent: !stillWalking)).tripStageMatch("dock-primary")
                    .disabled(planner.selected?.verified != true || planner.selected?.walkIssue != nil)
                    .accessibilityIdentifier("journey-board")
            }
            if let option = planner.selected, option.walks.indices.contains(index) {
                let leg = option.walks[index]
                // Whatever turned the buttons off is said beside them, at a change as at the start.
                if let issue = option.walkIssue { Text(live.text(issue)).liveFont(.caption).foregroundStyle(MapChrome.caution) }
                if let bike = leg.bike {
                    JourneyBikeStations(model: model, bike: bike, index: index)
                    // Said here only when the banner is saying something else.
                    if let instruction = planner.cyclingInstruction(at: index), instruction != planner.accessInstruction(at: index, date: Date()) {
                        Text(instruction).liveFont(.caption, weight: .semibold).accessibilityIdentifier("cycling-live-instruction")
                    }
                    BikeStationAlert(model: model, planner: planner)
                }
            }
        }
    }
}

struct JourneyArrivalView: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    var walk: WalkingLeg?
    /// Said instead of the next arrival when the rider cannot be there for it.
    var wait: String? = nil
    /// What the rider has to know about the change of buses here.
    var note: String? = nil
    /// Variants that stop here too but do not go where this ride does.
    private var otherVariants: [BusRoute] {
        guard !ride.route.isLoop else { return [] }
        let allowed = model.metadata.routeIDs(serving: ride)
        return model.metadata.variants(routeID: ride.route.id).filter { variant in
            !allowed.contains(variant.id) && model.metadata.orderedStops(routeID: variant.id, direction: ride.direction)
                .contains { $0.id == ride.boarding.id || $0.stationID == ride.boarding.stationID }
        }
    }
    var body: some View {
        TimelineView(.together(15)) { timeline in
            let eta = model.snapshot.estimates.value(routeID: ride.route.parentID, stopID: ride.boarding.id, at: timeline.date)
            VStack(alignment: .leading, spacing: 4) {
                // Live arrivals say nothing about a trip planned for later.
                if self.wait != nil || model.planner.scheduledDeparture == nil {
                let wait = self.wait ?? (ride.route.mode == .bus ? model.metadata.scheduledArrival(ride.boarding, at: timeline.date, unless: model.snapshot.estimates)?.label ?? EstimateFeed.label(eta) : model.metroWaitLabel(ride, at: timeline.date))
                HStack(alignment: .firstTextBaseline, spacing: 5) { Image(systemName: "clock").foregroundStyle(MapChrome.secondaryText); Text(wait) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(ride.route.mode == .bus ? (self.wait ?? AppText.text("路線到站：%@", wait)) : wait)
                    .liveFont(.subheadline, weight: .medium).monospacedDigit()
                }
                if ride.route.mode != .bus {
                    if ride.route.mode != .ferry, model.metadata.metro.someTrainsMiss(ride, at: model.planner.clock(timeline.date)) {
                        Text(AppText.text("有些列車不到「%@」，上車前請確認。", ride.alighting.localizedName)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                    }
                } else if case let others = otherVariants, !others.isEmpty {
                    let name = ride.route.localizedDisplayName
                    // Beside a 308A, 「308」 tells the rider nothing about which one this is: the stop does.
                    Text(others.contains { $0.localizedDisplayName.hasPrefix(name) } ? AppText.text("有些 %@ 不到「%@」，上車前請確認。", name, ride.alighting.localizedName)
                         : AppText.text("上車前請確認「%@」走法。", name)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                }
                if let note { Text(note).liveFont(.caption).foregroundStyle(MapChrome.caution).fixedSize(horizontal: false, vertical: true) }
                if note == nil, self.wait == nil, let eta, eta >= 0, let duration = walk?.duration, duration > Double(eta) + 45 {
                    Text(live.text("步行時間較長，這班可能趕不上。")).liveFont(.caption).foregroundStyle(MapChrome.caution)
                }
            }
        }
    }
}

struct JourneyAlternativePrompt: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let suggestion: TransitAppModel.JourneySuggestion
    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text(suggestion.savedSeconds.map { AppText.text("預計可省約 %@ 分", max(1,Int($0 / 60))) }
                    ?? AppText.text("有另一條可行路線"))
                    .liveFont(.subheadline, weight: .semibold).foregroundStyle(.primary)
                HStack(spacing: 4) {
                    if suggestion.option.walkingOnly { Label(AppText.text("步行"), systemImage: "figure.walk") }
                    ForEach(suggestion.option.walks.indices, id: \.self) { index in
                        if index > 0 && (suggestion.option.walks[index].bike != nil || suggestion.option.rides.indices.contains(index)) {
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(MapChrome.secondaryText)
                        }
                        if suggestion.option.walks[index].bike != nil {
                            Image(systemName: "bicycle")
                            if suggestion.option.bikeOnly { Text("YouBike") }
                            if suggestion.option.rides.indices.contains(index) {
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(MapChrome.secondaryText)
                            }
                        }
                        if suggestion.option.rides.indices.contains(index) {
                            let ride = suggestion.option.rides[index]
                            RouteBadge(name: ride.route.signName,
                                tintName: ride.route.name, compact: true)
                        }
                    }
                }.liveFont(.caption, weight: .semibold).lineLimit(1)
                // Where to go for it, which the badge alone does not say.
                if let boarding = suggestion.option.rides.first?.boarding, suggestion.option.walks.first?.bike == nil {
                    Text(AppText.text("在 %@ 上車", boarding.localizedName)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                        .lineLimit(1).truncationMode(.middle).accessibilityIdentifier("journey-alternative-boarding")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button { model.acceptJourneySuggestion() } label: {
                Text(AppText.text("改走")).liveFont(.subheadline, weight: .semibold)
                    .padding(.horizontal, 14).frame(minHeight: 44)
            }.buttonStyle(MapActionStyle(tint: Color(accentInk: live.appearance.accentColor))).accessibilityIdentifier("journey-alternative-accept")
            Button { model.dismissJourneySuggestion() } label: {
                CloseGlyph()
            }.buttonStyle(.plain)
                .accessibilityLabel(AppText.text("保留目前路線"))
                .accessibilityIdentifier("journey-alternative-dismiss")
        }.padding(.leading, 16).padding(.trailing, 5).padding(.vertical, 10)
            .phoneGlass(in: live.shape(.panel))
    }
}

struct JourneyGuideCard: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    var maxHeight: CGFloat? = nil
    let showJourney: () -> Void
    @State private var chooseVehicle = false
    /// The step on screen before the latest change, so a step forward rises into place and
    /// a step back ("返回等車") settles from above.
    @State private var shownStepIndex = 0
    @Namespace private var stageSpace
    /// The stops sheet grows out of the button that opens it.
    @Namespace private var sheetSpace
    private var riding: Bool { if planner.boardingRideIndex == nil, case .ride = planner.currentStep { return true }; return false }
    /// Changes only when the card moves to another stage or another route.
    private var stageKey: String { (planner.selectedID ?? "") + ":" + String(planner.stepIndex) + (planner.leftCar == nil ? "" : ":left") }
    private var stageTransition: AnyTransition {
        let rise: CGFloat = planner.stepIndex >= shownStepIndex ? 10 : -10
        return .asymmetric(insertion: .opacity.combined(with: .offset(y: rise)), removal: .opacity)
    }
    /// The ride as a line to the stop to get off at: a tap opens every stop along it.
    private func rideLine(_ ride: TransitRide) -> some View {
        Button { model.showingRideStops = true } label: {
            HStack(spacing: 6) {
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    let left = ride.route.mode == .bus ? model.onboardStops(for: ride, at: timeline.date).count : model.metroRemaining(ride, at: timeline.date).stops.count
                    RideTrack(symbol: ride.route.mode.symbol, tint: RouteTint.accent(for: ride.route.name), stops: ride.stopCount, remaining: left)
                        .tripStageMatch("dock-line")
                }
                Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(MapChrome.secondaryText)
            }.frame(minHeight: 48).contentShape(Rectangle())
        }
        .buttonStyle(PhonePressStyle())
        .sheetSource("ride-stops", in: sheetSpace)
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
        .accessibilityLabel(ride.route.mode == .bus ? AppText.text("沿途站牌") : AppText.text("沿線車站"))
        .accessibilityIdentifier("journey-ride-stops")
    }
    /// Which vehicle this is, in small type: right for most of the ride, and one tap from being corrected.
    @ViewBuilder private func rideFacts(_ ride: TransitRide, next: TransitRide?) -> some View {
        let plate = model.onboardPlate(for: ride)
        (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 10))) {
            if ride.route.mode != .bus {
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    MetroOnboardSummary(model: model, ride: ride, date: timeline.date, compact: true)
                }
            } else {
                Button { chooseVehicle = true } label: {
                    HStack(spacing: 5) {
                        Text(plate ?? AppText.text("選擇搭乘車牌")).monospaced(plate != nil).lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        Image(systemName: plate == nil ? "chevron.right" : "chevron.up.chevron.down").font(.caption2.weight(.bold))
                    }
                    .liveFont(.footnote, weight: .semibold)
                    // Without it the times cannot follow this bus, so an unchosen plate asks to be chosen.
                    .foregroundStyle(plate == nil ? Color(accentInk: live.appearance.accentColor) : MapChrome.secondaryText)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(PhonePressStyle()).accessibilityIdentifier("journey-onboard-vehicle")
                    // Small type under the line: the finger still gets 44 points, half of the difference borrowed from
                    // the gaps above and below and no more, so it covers neither the line nor the buttons.
                    .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 0 : -6)
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            if let next {
                Text(AppText.text("接著轉搭 %@ · %@", next.route.localizedName, next.boarding.localizedName)).liveFont(.footnote)
                    .foregroundStyle(MapChrome.secondaryText).lineLimit(2).multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
            }
        }
    }
    /// Alighting reminder (Pro), said in words: the one button that lets the rider stop watching the screen.
    private var reminderButton: some View {
        let asks = model.alightReminderState == .needsPermission, active = model.alightReminderActive
        return Button { if asks { model.requestAlightReminderAccess() } else { model.toggleAlightReminder() } } label: {
            HStack(spacing: 6) {
                Image(systemName: active ? "bell.badge.fill" : asks ? "bell.badge" : "bell").symbolSwap(active).symbolBounce(active)
                Text(asks ? AppText.text("需要允許通知") : active ? AppText.text("會提醒你下車") : AppText.text("提醒我下車")).lineLimit(1).minimumScaleFactor(0.75)
            }.padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(MapActionStyle(tint: asks ? MapChrome.caution : nil)).tripStageMatch("dock-secondary")
        .accessibilityValue(model.alightReminderStatus)
        .accessibilityIdentifier(asks ? "journey-reminder-permission" : "journey-alight-reminder")
    }
    var body: some View {
        if let option = planner.selected {
            // The header stays in place for the whole trip; only the stage below it changes,
            // and the actions shared by consecutive stages move instead of fading.
            VStack(alignment: .leading, spacing: planner.boardingRideIndex != nil ? 10 : 12) {
                JourneyDockHeader(model: model, planner: planner, showJourney: showJourney)
                VStack(alignment: .leading, spacing: riding ? 6 : 12) {
                    if let index = planner.carLeg {
                        JourneyCarStage(planner: planner, call: TaxiCall(planner, option: option, index: index), index: index,
                                        located: model.location.usableCoordinate != nil)
                    } else if planner.boardingRideIndex != nil {
                        JourneyWaitingStage(model: model, planner: planner)
                    } else if planner.arrived {
                        Button { Haptics.selection(); model.finishJourney() } label: {
                            Label(live.text("完成"), systemImage: "checkmark").liveFont(.body, weight: .bold).frame(maxWidth: .infinity, minHeight: 50)
                        }.buttonStyle(MapActionStyle(prominent: true)).tripStageMatch("dock-primary")
                    } else if case .ride(let index) = planner.currentStep {
                        let ride = option.rides[index]
                        rideLine(ride)
                        rideFacts(ride, next: option.rides.indices.contains(index + 1) ? option.rides[index + 1] : nil)
                        (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))) {
                            reminderButton
                            Button { model.alight() } label: {
                                Text(live.text("已下車")).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity, minHeight: 50)
                            }.buttonStyle(MapActionStyle(prominent: true)).tripStageMatch("dock-primary")
                                .accessibilityIdentifier("journey-alight")
                        }.liveFont(.body, weight: .semibold)
                    } else {
                        let index: Int = { if case .walk(let value) = planner.currentStep { return value }; return 0 }()
                        let cycling = option.walks.indices.contains(index) && option.walks[index].bike != nil
                        if cycling, let instruction = planner.cyclingInstruction(at: index) {
                            Text(instruction).liveFont(.subheadline, weight: .semibold)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("cycling-live-instruction")
                        }
                        if option.walks.indices.contains(index) {
                            // The minutes left are the trip's own, in the line above.
                            DockLine(symbol: planner.legSymbol(at: index), text: planner.walkingStatus(at: index, brief: true) ?? option.walks[index].timeLabel).accessibilityIdentifier("walking-live-status")
                        }
                        if cycling, let bike = option.walks[index].bike {
                            JourneyBikeStations(model: model, bike: bike, index: index)
                            BikeStationAlert(model: model, planner: planner)
                        }
                        (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))) {
                            Button {
                                if !planner.started { planner.begin() }
                                model.showWalkOnMap(index)
                            } label: {
                                Label(cycling ? live.text("看騎乘路線") : live.text("看步行路線"),
                                      systemImage: cycling ? "bicycle" : "figure.walk")
                                    .lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity, minHeight: 50)
                            }.buttonStyle(MapActionStyle(prominent: planner.stillWalkingToDestination(at: index))).tripStageMatch("dock-secondary").accessibilityHint(cycling ? AppText.text("在地圖查看騎乘路線") : AppText.text("在目前地圖查看步行路線"))
                            Button { if !planner.started { planner.begin() }; planner.advance() } label: {
                                Text(live.text("已抵達")).lineLimit(1).frame(maxWidth: .infinity, minHeight: 50)
                            }.buttonStyle(MapActionStyle(prominent: !planner.stillWalkingToDestination(at: index))).tripStageMatch("dock-primary")
                                .accessibilityIdentifier("journey-arrive")
                        }.liveFont(.body, weight: .semibold)
                    }
                }
                .id(stageKey)
                .transition(stageTransition)
            }
            .journeyDockSurface(maxHeight: maxHeight)
            .environment(\.tripStageNamespace, stageSpace)
            .smoothChanges(planner.currentStep)
            .smoothChanges(model.language)
            .onChange(of: planner.stepIndex, initial: true) { _, step in shownStepIndex = step }
            .sheet(isPresented: $model.showingRideStops) {
                if let ride = planner.activeRide { OnboardStopsView(model: model, ride: ride).opensFromSource("ride-stops", in: sheetSpace) }
            }
            .sheet(isPresented: $chooseVehicle) {
                if let ride = planner.activeRide { BoardedVehiclePicker(model: model, ride: ride) }
            }
        }
    }
}

/// The Apple Maps style instruction at the top of the map: what to do now in
/// large type, with the following step in a slim strip underneath.
struct JourneyInstructionBanner: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    @Namespace private var stageSpace
    var body: some View {
        if let option = planner.selected {
            // One container, so the dark card stays where it is and only its wording changes. As a Group every
            // new instruction was a new card, which came in from above over the clock.
            ZStack(alignment: .topLeading) {
                // The leading badge or symbol and the main figure stand for the same things in
                // every stage, so they move to their new place while the wording fades over.
                if let index = planner.boardingRideIndex, option.rides.indices.contains(index) {
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        WaitingBannerContent(model: model, ride: option.rides[index], date: timeline.date)
                    }
                } else if case .ride(let index) = planner.currentStep, option.rides.indices.contains(index) {
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        RidingBannerContent(model: model, ride: option.rides[index], date: timeline.date)
                    }
                    // The whole sign leads to the stops ahead, like the line in the card below.
                    .contentShape(Rectangle()).onTapGesture { Haptics.selection(); model.showingRideStops = true }
                } else if let index = planner.carLeg {
                    CarBannerContent(planner: planner, index: index)
                } else {
                    WalkingBannerContent(planner: planner)
                }
            }
            .environment(\.tripStageNamespace, stageSpace)
            // The banner floats over the map above the trip sheet: at the largest text sizes it grew past
            // the middle of the screen and covered the sheet's own controls (結束 among them).
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .modifier(InstructionBannerSurface())
            .modifier(TurnTap(turn: planner.nextWalkingTurn))
            .smoothChanges(planner.nextWalkingTurn?.turn)
            .smoothChanges(planner.currentStep)
            .smoothChanges(planner.selectedID)
        }
    }
}

private struct TripStageNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}
extension EnvironmentValues {
    /// Shared by the views of one trip card or banner across its stages.
    var tripStageNamespace: Namespace.ID? {
        get { self[TripStageNamespaceKey.self] }
        set { self[TripStageNamespaceKey.self] = newValue }
    }
}
private struct TripStageMatch: ViewModifier {
    @Environment(\.tripStageNamespace) private var namespace
    let id: String
    @ViewBuilder func body(content: Content) -> some View {
        if let namespace { content.matchedGeometryEffect(id: id, in: namespace) } else { content }
    }
}
extension View {
    /// Marks the view that stands for `id` in the current trip stage; the next stage's view
    /// with the same id takes over its frame instead of appearing from nowhere.
    func tripStageMatch(_ id: String) -> some View { modifier(TripStageMatch(id: id)) }
}

struct InstructionBannerSurface: ViewModifier {
    @Environment(\.liveSettings) private var live
    func body(content: Content) -> some View {
        let shape = live.shape(.card)
        content.foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.17, alpha: 0.97) : UIColor(white: 0.11, alpha: 0.95) })))
            .overlay { shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 0.6) }
            .shadow(color: .black.opacity(0.24), radius: 16, y: 6)
    }
}

struct BannerStrip<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.white.opacity(0.14)).frame(height: 0.6)
            (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))) { content }
                .liveFont(.subheadline).foregroundStyle(Color.white.opacity(0.8))
                .padding(.horizontal, 16).padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Stacked at the largest text sizes, a spacer inside grew into an empty band.
        .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
    }
}

private struct WaitingBannerContent: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    let date: Date
    /// The ride whose bus already announced itself, so an estimate that dips under a
    /// minute, refreshes back over it and dips again taps only once.
    @State private var announcedRide: String?
    var body: some View {
        let guide = BoardingGuide(ride: ride, metadata: model.metadata, snapshot: model.snapshot, at: date)
        let boarding = model.boardingInformation(ride, at: date)
        let access = model.planner.accessInstruction(at: model.planner.boardingRideIndex ?? 0, date: date)
        let arriving = ride.route.mode == .bus && guide.arrivingSoon
        // At accessibility sizes the badge, the instruction and the wait stack, so neither the
        // stop name nor the minutes are cut down to "…".
        let large = dynamicTypeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: 0) {
            (large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(alignment: .center, spacing: 12))) {
                RouteBadge(name: ride.route.signName, tintName: ride.route.name)
                    .attentionPulse(arriving, color: Color(liveHex: "#6EE7A0"), cornerRadius: live.radius(.badge))
                    .tripStageMatch("banner-lead")
                    .accessibilityIdentifier("boarding-route")
                VStack(alignment: .leading, spacing: 2) {
                    // A variant named after its destination ("307莒光往撫遠街") takes the direction's place on
                    // that way only: on the way back, or under any other name, the direction comes first.
                    let end = ride.route.localizedDestination(direction: ride.direction), towards = live.text("往 ") + end
                    let variant = ride.route.localizedDisplayName
                    let named = ride.route.mode == .bus && variant != ride.route.localizedName
                        && model.metadata.routeIDs(serving: ride).filter({ model.metadata.routes[$0] != nil }).count <= 1
                    Text(!named ? towards : !end.isEmpty && variant.hasSuffix("往" + end) ? variant : towards + " · " + variant)
                        .liveFont(.caption).foregroundStyle(Color.white.opacity(0.72)).lineLimit(1)
                    // On the way to a metro station its exit sign stands beside the name; at the station the
                    // sign with the person walking in replaces the sentence.
                    let sign = access == nil ? nil : model.planner.boardingAccess
                    let walking = access != nil && access == AppText.text("步行至 %@", ride.boarding.localizedName)
                    BannerTitle(text: access ?? (live.text("上車 · ") + ride.boarding.localizedName),
                                shown: walking || sign != nil && access == sign?.text ? ride.boarding.localizedName : nil, sign: sign, symbol: walking ? "figure.walk" : nil)
                        .accessibilityIdentifier("journey-current-instruction")
                    if live.language == .english { Text(ride.boarding.name).liveFont(.caption).foregroundStyle(Color.white.opacity(0.72)) }
                }
                // The instruction takes all the room left beside the wait; hugging its own text, with a
                // spacer after it, made a narrow column on small screens that cut long stop names short.
                .frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                VStack(alignment: large ? .leading : .trailing, spacing: 2) {
                    let wait = boarding.label
                    // Minutes are read at a glance; a status ("Outside operating hours") is a sentence and wraps.
                    let counts = wait.contains(where: \.isNumber)
                    Text(wait).liveFont(counts ? .title : .subheadline, weight: .bold, design: .rounded)
                        .monospacedDigit().multilineTextAlignment(large ? .leading : .trailing)
                        .lineLimit(counts ? 1 : 2).minimumScaleFactor(counts ? 0.55 : 0.85).fixedSize(horizontal: false, vertical: !counts)
                        .liveNumericText(wait, countsDown: true)
                        .accessibilityIdentifier("boarding-official-arrival")
                    if !boarding.source.isEmpty { Text(boarding.source)
                        // 「Reachable service · Headway estimate」 takes two lines; cut off, it said 「H…」.
                        .liveFont(.caption, weight: .semibold).lineLimit(live.language == .english ? 2 : 1).minimumScaleFactor(0.75)
                        .multilineTextAlignment(large ? .leading : .trailing)
                        .foregroundStyle((guide.estimateSeconds ?? -1) >= 0 ? Color(liveHex: "#6EE7A0") : Color.white.opacity(0.72)) }
                }.frame(width: large ? nil : live.language == .english ? 112 : 98, alignment: large ? .leading : .trailing).tripStageMatch("banner-figure")
            }
            .padding(.horizontal, 16).padding(.vertical, 13)
            // On the way there the corner ahead matters more than where the ride will end.
            if let next = model.planner.nextWalkingTurn, model.planner.stillWalking(at: model.planner.boardingRideIndex ?? 0) {
                BannerStrip {
                    let distance = distanceLabel(WalkingTurn.shownMeters(next.meters))
                    Label { Text(next.turn.text).fontWeight(.semibold).lineLimit(large ? 3 : 1).minimumScaleFactor(0.8) }
                        icon: { Image(systemName: next.turn.direction.symbol).fontWeight(.bold).symbolSwap(next.turn.direction) }
                        .foregroundStyle(.white)
                    Spacer(minLength: 4)
                    Text(distance).fontWeight(.semibold).monospacedDigit().lineLimit(1).fixedSize().liveNumericText(distance, countsDown: true)
                }
                .accessibilityElement(children: .combine).accessibilityIdentifier("walking-turn")
            } else {
            BannerStrip {
                // The same ring, line and dot as the trip's own timeline, laid on its side.
                RideSpan()
                // The header already names the line and direction; repeating them here was
                // truncated ("接著搭 文湖線 · 往…"). Where to get off is the useful next fact.
                Text(ride.alighting.localizedName).fontWeight(.semibold).lineLimit(1).minimumScaleFactor(0.85)
                    .accessibilityLabel(AppText.text("在「%@」下車", ride.alighting.localizedName))
                Spacer(minLength: 4)
                let minutes = max(1, Int(ceil(model.plannedRideTime(ride, at: date).seconds / 60)))
                Text(AppText.stops(ride.stopCount) + " · " + (ride.train != nil ? AppText.minutes(minutes) : AppText.about(minutes)))
                    .accessibilityLabel(AppText.text("搭乘 %@ 站", ride.stopCount) + " · " + AppText.about(minutes))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            }
            }
        }
        .sensoryFeedback(.impact(weight: .heavy), trigger: announcedRide) { _, new in new != nil }
        .onChange(of: ride.route.mode == .bus && guide.arrivingSoon) { _, soon in
            if soon { announcedRide = ride.id }
        }
    }
}

/// A stop name in the navigation banner is never broken in the middle ("下車 · 萬／大路"):
/// it stays on one line, and when the whole instruction does not fit, the action takes
/// the first line and the stop name the second.
private struct BannerTitle: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let text: String
    /// What is drawn when `sign` says part of the sentence; VoiceOver always reads `text`.
    var shown: String? = nil
    var sign: StationAccess? = nil
    var symbol: String? = nil
    /// The part in brackets tells stops of one name apart (「捷運國父紀念館站(忠孝)」), so a name too
    /// long for one line moves it to the next instead of cutting it off.
    private static func signLines(_ name: String) -> [String] {
        guard let bracket = name.firstIndex(where: { $0 == "(" || $0 == "（" }), bracket != name.startIndex else { return [name] }
        return [String(name[..<bracket]).trimmingCharacters(in: .whitespaces), String(name[bracket...])]
    }
    var body: some View {
        let parts = text.components(separatedBy: " · ")
        let large = dynamicTypeSize.isAccessibilitySize
        Group {
            if let sign {
                ChipFlow(spacing: 7) {
                    Text(shown ?? text).lineLimit(large ? 3 : 2).minimumScaleFactor(0.8)
                    ExitSign(access: sign).padding(.vertical, 2)
                }
                .accessibilityElement(children: .ignore).accessibilityHidden(true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    Color.clear.accessibilityElement().accessibilityLabel(shown == nil ? text + " · " + sign.text : text)
                        .accessibilityAddTraits(.isStaticText)
                }
            } else if parts.count < 2 {
                // A sentence such as 「步行至 …」 or 「從 內湖站出口1 進站」 stays on one line when it fits;
                // otherwise Chinese wraps only between words, so on an iPhone SE the stop name is never
                // split in the middle (「果菜／市場」). English already wraps between words and may step
                // down in size to stay within three lines instead of being cut short.
                Group {
                    let text = shown ?? text
                    if text.unicodeScalars.contains(where: \.properties.isIdeographic) {
                        ViewThatFits(in: .horizontal) {
                            Text(text).lineLimit(1)
                            ChipFlow(spacing: 5) {
                                ForEach(Array(text.split(separator: " ").flatMap { Self.signLines(String($0)) }.enumerated()), id: \.offset) { _, word in
                                    Text(word).lineLimit(1).minimumScaleFactor(0.75)
                                }
                            }
                        }
                    } else {
                        Text(text).lineLimit(large ? nil : 3).minimumScaleFactor(0.8)
                    }
                }
                // VoiceOver reads the sentence once, from an element covering the instruction's column,
                // instead of word by word.
                .accessibilityElement(children: .ignore)
                .accessibilityHidden(true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    Color.clear.accessibilityElement().accessibilityLabel(text).accessibilityAddTraits(.isStaticText)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    Text(text).lineLimit(1)
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                            ViewThatFits(in: .horizontal) {
                                Text(part).lineLimit(1)
                                VStack(alignment: .leading, spacing: 0) {
                                    ForEach(Array(Self.signLines(part).enumerated()), id: \.offset) { _, line in
                                        Text(line).lineLimit(large ? 3 : line.unicodeScalars.contains(where: \.properties.isIdeographic) ? 1 : 2).minimumScaleFactor(0.75)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .liveFont(.title3, weight: .bold)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, symbol == nil ? 0 : 24)
        .overlay(alignment: .topLeading) { if let symbol { Image(systemName: symbol).liveFont(.title3, weight: .bold).accessibilityHidden(true) } }
    }
}

private struct RidingBannerContent: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    let date: Date
    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        if ride.route.mode != .bus {
            let remaining = model.metroRemaining(ride, at: date)
            // Marked and tapped as on a bus: the stop to get off at is the one thing not to miss.
            let alightNext = remaining.stops.first?.id == ride.alighting.id
            VStack(alignment: .leading, spacing: 0) {
                (large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))) {
                    RouteBadge(name: ride.route.signName, tintName: ride.route.name).tripStageMatch("banner-lead")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ride.route.towardLabel(direction: ride.direction)).liveFont(.caption).foregroundStyle(Color.white.opacity(0.72))
                        BannerTitle(text: AppText.text("下車 · ") + ride.alighting.localizedName)
                        if live.language == .english { Text(ride.alighting.name).liveFont(.caption).foregroundStyle(Color.white.opacity(0.72)) }
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: large ? .leading : .trailing, spacing: 2) {
                        let minutes = max(0, Int(ceil(remaining.seconds / 60)))
                        Text(AppText.minutes(minutes)).liveFont(.title, weight: .bold).monospacedDigit()
                            .liveNumericText(minutes, countsDown: true)
                        Text(AppText.remainingStops(remaining.stops.count)).liveFont(.caption).foregroundStyle(Color.white.opacity(0.72))
                    }.tripStageMatch("banner-figure")
                }.padding(.horizontal, 16).padding(.vertical, 13)
                BannerStrip {
                    Image(systemName: ride.route.mode.symbol).foregroundStyle(alightNext ? Color(liveHex: "#FFD60A") : Color.white.opacity(0.8))
                    Text(remaining.stops.first.map { (alightNext ? AppText.text("下一站下車 · ") : AppText.text("下一站 · ")) + $0.localizedName } ?? AppText.text("準備下車"))
                        .fontWeight(alightNext ? .semibold : nil).lineLimit(1)
                        .foregroundStyle(alightNext ? Color(liveHex: "#FFD60A") : Color.white.opacity(0.8))
                    Spacer(minLength: 0)
                }
            }
            .sensoryFeedback(.warning, trigger: alightNext) { _, new in new }
        } else {
        let bus = model.onboardVehicle(for: ride)
        let journey = bus.flatMap { model.metadata.journey(routeID: $0.routeID, direction: $0.direction) }
        let progress = bus.flatMap { vehicle in journey?.progress(stopID: ride.alighting.id, vehicle: vehicle, at: date) }
        let stops = model.onboardStops(for: ride, at: date)
        let next = stops.first
        let alightNext = next?.id == ride.alighting.id
        VStack(alignment: .leading, spacing: 0) {
            (large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(alignment: .center, spacing: 12))) {
                RouteBadge(name: ride.route.signName, tintName: ride.route.name).tripStageMatch("banner-lead")
                VStack(alignment: .leading, spacing: 2) {
                    Text(live.text("往 ") + ride.route.localizedDestination(direction: ride.direction))
                        .liveFont(.caption).foregroundStyle(Color.white.opacity(0.72)).lineLimit(1)
                    // Same "action · stop" form as the boarding banner.
                    BannerTitle(text: (progress?.distance ?? 0) < -20 ? AppText.text("已通過「%@」", ride.alighting.localizedName) : live.text("下車 · ") + ride.alighting.localizedName)
                    if live.language == .english { Text(ride.alighting.name).liveFont(.caption).foregroundStyle(Color.white.opacity(0.72)) }
                }
                // The stop to get off at takes the room; the time keeps a fixed column, as in the waiting banner.
                .frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                VStack(alignment: large ? .leading : .trailing, spacing: 2) {
                    let alighting = model.onboardStopTimeLabel(ride, stopID:ride.alighting.id,at:date)
                    Text(alighting)
                        .liveFont(.title3, weight: .bold).monospacedDigit().lineLimit(2).minimumScaleFactor(0.7)
                        .multilineTextAlignment(large ? .leading : .trailing).liveNumericText(alighting, countsDown: true)
                    if let count = stops.firstIndex(where: { $0.id == ride.alighting.id }) {
                        Text(AppText.remainingStops(count+1)).liveFont(.caption).foregroundStyle(Color.white.opacity(0.72))
                            .liveNumericText(count, countsDown: true)
                    }
                }.frame(width: large ? nil : live.language == .english ? 120 : 112, alignment: large ? .leading : .trailing).tripStageMatch("banner-figure")
            }
            .padding(.horizontal, 16).padding(.vertical, 13)
            .accessibilityElement(children: .combine).accessibilityIdentifier("journey-alighting-time")
            BannerStrip {
                if let next {
                    if (model.onboardProgress?.isFresh(at:date) == true && model.onboardProgress?.source == .phone) || bus.map({ model.isRiderAnchored($0) }) == true {
                        // The bus follows the rider's own fix, so its position is live rather than delayed.
                        Image(systemName: "location.fill").font(.caption2.weight(.bold)).foregroundStyle(Color(liveHex: "#6EA8FF"))
                            .frame(width: 12).accessibilityLabel(AppText.text("依你的定位即時更新"))
                    } else {
                        Circle().fill(Color(liveHex: alightNext ? "#FFD60A" : "#6EA8FF")).frame(width: 8, height: 8)
                            .attentionPulse(alightNext, color: Color(liveHex: "#FFD60A"))
                            .frame(width: 12)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text((next.id == ride.alighting.id ? AppText.text("下一站下車 · ") : AppText.text("下一站 · ")) + next.localizedName).lineLimit(1)
                            .fontWeight(alightNext ? .semibold : nil)
                            .foregroundStyle(alightNext ? Color(liveHex: "#FFD60A") : Color.white.opacity(0.8))
                        if live.language == .english { Text(next.name).liveFont(.caption) }
                    }
                    Spacer(minLength: 4)
                    Text(model.onboardStopTimeLabel(ride, stopID:next.id,at:date))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                } else {
                    Image(systemName: "bus").font(.caption.weight(.semibold))
                    Text(AppText.text("準備下車")).lineLimit(2)
                }
            }
            .accessibilityElement(children: .combine).accessibilityIdentifier("journey-next-stop")
        }
        .sensoryFeedback(.warning, trigger: alightNext) { _, new in new }
        }
    }
}

/// In a car, or waiting for one: where to, and how long the drive still takes.
private struct CarBannerContent: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var planner: JourneyPlannerModel
    let index: Int
    var body: some View {
        if let option = planner.selected, option.walks.indices.contains(index) {
            let leg = option.walks[index], stop = option.rides.indices.contains(index) ? option.rides[index].boarding : nil
            let minutes = max(1, Int(ceil((planner.remainingDrive(at: index) ?? leg.drivingSeconds) / 60)))
            let place = stop?.localizedName ?? planner.destination?.localizedName ?? AppText.text("目的地")
            let waiting = planner.carRide == .called
            HStack(spacing: 14) {
                Image(systemName: waiting ? "hourglass" : "car.fill").font(.system(size: 28, weight: .semibold)).foregroundStyle(Color.white)
                    .symbolSwap(waiting).frame(width: 40).tripStageMatch("banner-lead")
                VStack(alignment: .leading, spacing: 2) {
                    Text(planner.carRide == .aboard ? AppText.text("搭車前往") : waiting ? AppText.text("前往「%@」", place) : AppText.text("先叫車前往"))
                        .liveFont(.caption).foregroundStyle(Color.white.opacity(0.72))
                    HStack(spacing: 7) {
                        Text(waiting ? AppText.text("等車來") : place)
                            .liveFont(.title3, weight: .bold).lineLimit(2).minimumScaleFactor(0.8)
                        if !waiting, stop != nil, let access = leg.stationAccess, access.named { ExitSign(access: access) }
                    }
                    if live.language == .english, let name = stop?.name ?? planner.destination?.name {
                        Text(name).liveFont(.caption).foregroundStyle(Color.white.opacity(0.72))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                VStack(alignment: .trailing, spacing: 2) {
                    // Before the ride begins the figure would read as how long until the car comes.
                    if planner.carRide != .aboard { Text(AppText.text("車程")).liveFont(.caption).foregroundStyle(Color.white.opacity(0.72)) }
                    Text(AppText.about(minutes)).liveFont(.title3, weight: .bold).monospacedDigit().lineLimit(1).fixedSize()
                        .liveNumericText(minutes, countsDown: true).tripStageMatch("banner-figure")
                }
            }.padding(.horizontal, 16).padding(.vertical, 15)
                .accessibilityElement(children: .combine).accessibilityIdentifier("car-banner")
        }
    }
}

private struct WalkingBannerContent: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var planner: JourneyPlannerModel
    /// On a cycling leg the instruction changes as the rider fetches, rides and returns the bike.
    private var cyclingInstruction: String? {
        guard case .walk(let index) = planner.currentStep else { return nil }
        return planner.cyclingInstruction(at: index)
    }
    var body: some View {
        // The place itself is named on the card below; up here stands the next thing to do.
        if !planner.arrived, let next = planner.nextWalkingTurn {
            WalkingTurnRow(turn: next.turn, meters: next.meters).padding(.horizontal, 16).padding(.vertical, 15)
        } else { towards }
    }
    private var towards: some View {
        HStack(spacing: 14) {
            Image(systemName: planner.arrived ? "checkmark.circle.fill" : cyclingInstruction != nil ? "bicycle" : planner.driving ? "car.fill" : "figure.walk")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(planner.arrived ? Color(liveHex: "#6EE7A0") : Color.white)
                .symbolSwap(planner.arrived ? 2 : cyclingInstruction != nil ? 1 : 0).symbolBounce(planner.arrived)
                .frame(width: 40).tripStageMatch("banner-lead")
            VStack(alignment: .leading, spacing: 2) {
                Text(planner.arrived ? live.text("已抵達") : cyclingInstruction
                     ?? AppText.text(planner.driving ? "前往「%@」" : "走到「%@」", planner.destination?.localizedName ?? AppText.text("目的地")))
                    .liveFont(.title3, weight: .bold).lineLimit(2).minimumScaleFactor(0.8)
                if live.language == .english, let name = planner.destination?.name {
                    Text(name).liveFont(.caption).foregroundStyle(Color.white.opacity(0.72))
                }
                // Leaving a metro station: name the exit that faces the destination.
                if !planner.arrived, let access = planner.selected?.walks.last?.stationAccess, access.named,
                   let station = planner.selected?.rides.last?.alighting, station.mode != .bus {
                    HStack(spacing: 7) {
                        ExitSign(access: access)
                        Text(station.localizedName).liveFont(.subheadline, weight: .semibold).foregroundStyle(Color.white.opacity(0.85))
                            .lineLimit(1).minimumScaleFactor(0.75)
                    }.padding(.top, 3)
                        .accessibilityElement(children: .ignore).accessibilityLabel(access.text)
                        .accessibilityIdentifier("walking-metro-exit")
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 15)
    }
}

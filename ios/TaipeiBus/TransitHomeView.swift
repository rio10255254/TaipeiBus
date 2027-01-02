import SwiftUI
import MapKit
import TransitCore

/// How high the transit sheet stands.
@MainActor final class SheetHeight: ObservableObject { @Published var detent: PresentationDetent = .height(330) }

/// The heights a sheet can stand at, on their own. Written out with the rest of the screen they were set again
/// with every arrival that came in, and with them the height SwiftUI last knew of: a sheet just pulled up
/// was seen to fall back by itself. Everything here should compare equal from one update of the screen to the next.
private struct TransitSheetHeights: ViewModifier {
    enum Showing { case selection, stops, search }
    let showing: Showing
    @ObservedObject var height: SheetHeight
    private var heights: Set<PresentationDetent> {
        switch showing {
        case .selection: [.height(330), .height(520), .large]
        case .stops: [.height(390), .large]
        case .search: [.large]
        }
    }
    func body(content: Content) -> some View {
        content.presentationDetents(heights, selection: $height.detent)
    }
}
private struct JourneySheetHeights: ViewModifier {
    /// nil while the sheet only stands at full height.
    let preview: PresentationDetent?
    @Binding var detent: PresentationDetent
    private var heights: Set<PresentationDetent> {
        guard let preview else { return [.large] }
        // The one it stands at stays allowed while the preview's own height is changing.
        return [preview, detent, .height(560), .large]
    }
    func body(content: Content) -> some View {
        content.presentationDetents(heights, selection: $detent)
    }
}

struct TransitHomeView: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    @ObservedObject private var sheetHeight: SheetHeight
    @ObservedObject private var location: LocationService
    @ObservedObject private var planner: JourneyPlannerModel
    @ObservedObject private var purchases: ProPurchases
    @ObservedObject private var commutes: CommuteLibrary
    @ObservedObject private var departures: DepartureReminders
    @ObservedObject private var stationWalk: StationWalkingNavigation
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }
    private var journeyPreviewDetent: PresentationDetent {
        if dynamicTypeSize.isAccessibilitySize || live.appearance.textScale > 1.25 { return .fraction(0.82) }
        return .height(previewHeight)
    }
    /// Once everything has been compared, a trip with one or two ways to go leaves the rest of the panel to the map.
    private var previewHeight: CGFloat {
        Self.fullPreviewHeight + (live.language == .english ? 22 : 0) - CGFloat(3 - panelRoutes) * 46
            + (planner.morningOnly ? live.language == .english ? 38 : 22 : 0)
    }
    /// The conditions, three routes with one of them open, and 「全部路線」 clear of the home indicator. English adds a line
    /// to the open route.
    private static let fullPreviewHeight: CGFloat = 408
    /// The routes the panel has room for. Set once they have been compared, not while they come in, or the panel
    /// would breathe with each of them.
    @State private var panelRoutes = 3
    /// A panel growing shorter takes 「出發」 to where 「步驟」 was. Under a rider who has picked a route it only ever
    /// grows, for a route that would not fit.
    private func fitPanel(_ count: Int, settled: Bool) {
        guard count > 0 else { panelRoutes = 3; return }
        let routes = min(3, count)
        guard settled, routes > panelRoutes || routes < panelRoutes && !planner.selectionChosen else { return }
        panelRoutes = routes
    }
    @State private var viewportHeight: CGFloat = 0
    @State private var showSearch = false
    @State private var showDetails = false
    @State private var showInformation = false
    @State private var showJourney = false
    @State private var showJourneyItinerary = false
    @State private var journeyDetent: PresentationDetent = .large
    @State private var journeyPanelHeight: CGFloat = 408
    @State private var pendingJourneyDetail = false
    @State private var stationWalkReturnDetails = false
    @State private var sunDown = false
    @State private var stationWalkReturnSearch = false
    @State private var bottomControlsHeight: CGFloat = 210
    /// The capsules at the top left (live trains, data status), which a card on the map keeps clear of.
    @State private var topNotes = CGRect.zero
    @State private var bannerHeight: CGFloat = 0
    @State private var lastLocationFocus: Coordinate?
    @State private var lastJourneyOptionID: String?
    @State private var lastJourneyStep: JourneyStep?
    // Retain the reference here; only the label/probe children observe frame updates.
    @State private var selectionOverlay = MapSelectionOverlay()
    /// Sheets that grow out of the control that opened them.
    @Namespace private var sheetSpace

    init(model: TransitAppModel) {
        self.model = model
        sheetHeight = model.sheetHeight
        location = model.location
        planner = model.planner
        purchases = model.purchases; commutes = model.commutes; departures = model.departures
        stationWalk = model.stationWalk
    }

    private var hasTransitSelection: Bool { model.selectedStationID != nil || model.selectedRouteID != nil || model.selectedVehicleID != nil }
    /// The metro is part of what is on screen: a trip that rides it, a metro station or a metro line.
    private var metroInView: Bool {
        planner.selected?.rides.contains { $0.route.mode.isMetro } == true || model.selectedStation?.mode.isMetro == true ||
            model.selectedRoute.map { $0.mode != .bus } == true
    }
    private var hasSelection: Bool { hasTransitSelection || planner.selected != nil || stationWalk.isActive }
    private var routeMapPreview: Bool { showJourney && !planner.started && planner.selected != nil }
    /// The navigation instruction sits above the map whenever a trip is on the map itself.
    private var showsBanner: Bool {
        (planner.started || stationWalk.isActive) && !showDetails && !showSearch && !showJourney && !pendingJourneyDetail
    }
    private var bannerOffset: CGFloat { showsBanner ? bannerHeight + 10 : 0 }
    private var nearbyStations: [Station] {
        guard live.display.nearbyStops, !model.cityFleetMode, !hasSelection, let position = location.usableCoordinate, position.isInTaiwan else { return [] }
        return Array(model.riderSurroundings.stations(within: 800, of: position, in: model.metadata).prefix(2))
    }

    private func mapBottomInset(_ geometry: GeometryProxy) -> CGFloat {
        let panel: CGFloat
        if showJourney {
            // A page update can briefly report the hosting content's ideal height.
            // Fixed detents already tell us which part of the map the sheet covers.
            if journeyDetent == .height(previewHeight) { panel = previewHeight }
            else if journeyDetent == .height(560) { panel = 560 }
            else { panel = min(journeyPanelHeight, geometry.size.height) }
        }
        else if showDetails || pendingJourneyDetail || (showSearch && hasTransitSelection) { panel = sheetHeight.detent == .height(520) ? 520 : 330 }
        else if showSearch { panel = 390 }
        else { panel = bottomControlsHeight }
        return panel + geometry.safeAreaInsets.bottom + 24
    }

    private var mapContent: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                NativeBusMap(model: model, planner: planner, stationWalk: stationWalk, location: location.displayCoordinate,
                             bottomInset: mapBottomInset(geometry),
                             topInset: geometry.safeAreaInsets.top + 64 + bannerOffset,
                             reduceMotion: reduceMotion, selectionOverlay: selectionOverlay)
                    .ignoresSafeArea()
                    .accessibilityLabel(live.text("一路地圖"))
#if DEBUG
                    .accessibilityIdentifier("native-map").accessibilityValue(selectionOverlay.cameraState)
#endif
                if !showDetails && !showSearch && !showJourney && !pendingJourneyDetail && !stationWalk.isActive {
                    MapContextLabels(model: model, overlay: selectionOverlay, bottomClearance: bottomControlsHeight + 10 * CGFloat(live.appearance.spacingScale), topClearance: bannerOffset,
                                     notes: topNotes) { showDetails = true }
                }
                topChrome
                if routeMapPreview, geometry.size.height - journeyPanelHeight > 220 {
                    VStack {
                        Spacer()
                        HStack { Spacer(); MapLocationControl(model:model,location:location) }
                    }.padding(.trailing,16).padding(.bottom,mapBottomInset(geometry) + 10)
                }
#if DEBUG
                Text(model.rideActivityDebug).font(.system(size: 1)).foregroundStyle(.clear)
                    .frame(width: 1, height: 1).accessibilityIdentifier("debug-live-activity").allowsHitTesting(false)
                if ProcessInfo.processInfo.arguments.contains("--test-navigation-readiness") {
                    let state: [String: Any] = ["started": planner.started, "step": planner.stepIndex,
                        "background": location.backgroundNavigation, "pro": purchases.hasPro,
                        "notifications": model.navigationReadiness.notifications.rawValue,
                        "reminderReady": model.alightReminderActive, "liveActivity": model.liveActivityRunning]
                    let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
                    Text(data.map { String(decoding: $0, as: UTF8.self) } ?? "")
                        .font(.system(size: 1)).foregroundStyle(.clear).frame(width: 1, height: 1)
                        .accessibilityIdentifier("navigation-readiness-state").allowsHitTesting(false)
                }
                if ProcessInfo.processInfo.arguments.contains("--test-journey-selection") {
                    Text(planner.selectedID ?? "").font(.system(size: 1)).foregroundStyle(.clear)
                        .frame(width: 1, height: 1).accessibilityIdentifier("journey-selected-state").allowsHitTesting(false)
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        let records: [[String: Any]] = planner.options.map { option in
                            let timing = model.journeyDuration(option, at: timeline.date)
                            let rush: Double = planner.hastes[option.id]?.seconds ?? 0, tight: Double = timing?.change?.seconds ?? 0
                            return ["id": option.id, "verified": option.verified, "can_start": planner.canUse(option), "label": planner.optionLabels[option.id] ?? "",
                                "transfers": max(0, option.rides.count - 1),
                                "bike_legs": option.walks.indices.filter { option.walks[$0].bike != nil },
                                "bike_ride_minutes": option.walks.compactMap { $0.bike?.ridingMinutes },
                                "modes": option.rides.map { $0.route.mode == .bus ? "bus" : $0.route.mode.isTrain ? "train" : $0.route.mode == .ferry ? "ferry" : "metro" },
                                "boarding_name": option.rides.first?.boarding.name ?? "", "ride_stop_count": option.rides.first?.stopCount ?? 0,
                                "total": timing?.totalSeconds ?? -1, "travel": timing?.travelSeconds ?? -1,
                                "walking": timing?.walkingSeconds ?? -1, "waiting": timing?.waitingSeconds ?? -1,
                                "riding": timing?.ridingSeconds ?? -1, "trip": timing?.tripSeconds ?? -1, "stranded": timing?.strandedSeconds ?? -1, "unknown": timing?.unknownWaits ?? -1,
                                "rush": rush, "tight": tight,
                                "duration_label": timing?.label ?? "", "waiting_label": timing?.waitingLabel ?? "",
                                "arrival_label": timing?.arrivalLabel ?? ""]
                        }
                        let value: [String: Any] = ["itinerary": showJourneyItinerary, "promotions": planner.promotions, "route_panel_open": showJourney, "planning": planner.planning, "checking": planner.checkingWalks, "message": planner.message ?? "", "pool": planner.testPool, "empty_message": planner.emptyOptionsMessage ?? "", "origin_ready": planner.origin != nil, "metadata_routes": model.metadata.routes.count, "selected": planner.selectedID ?? "", "started": planner.started, "step": planner.stepIndex, "suggestion": model.journeySuggestion?.id ?? "", "comparison_changed": planner.comparisonChanged, "better": planner.better?.id ?? "", "promoted": planner.promoted?.id ?? "", "options": records,
                            "timeline": planner.timeline, "streets": DirectionsRequestGate.shared.statistics.summary]
                        let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
                        Text(data.map { String(decoding: $0, as: UTF8.self) } ?? "")
                            .font(.system(size: 1)).foregroundStyle(.clear).frame(width: 1, height: 1)
                            .accessibilityIdentifier("journey-timing-state").allowsHitTesting(false)
                    }
                }
                if ProcessInfo.processInfo.arguments.contains("--test-map-controls") {
                    DebugMapCameraText(overlay: selectionOverlay)
                }
                if ProcessInfo.processInfo.arguments.contains("--test-zoom-performance") {
                    DebugZoomPerformanceControls().padding(.top, 146)
                }
                if let notice = model.previewNotice {
                    Text(live.text(notice)).liveFont(.caption, weight: .semibold).padding(8)
                        .dynamicTypeSize(...DynamicTypeSize.large)
                        .background(Color.orange.opacity(0.9), in: Capsule()).padding(.top, 80 * CGFloat(live.appearance.spacingScale))
                }
#endif

                ZStack(alignment: .top) { selectionCapsules }
                    .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: capsuleState)
                if !showDetails && !showSearch && !showJourney && !pendingJourneyDetail {
                    bottomChrome
                }
                ZStack(alignment: .top) {
                    if model.metadata.routes.isEmpty, model.loadError != nil {
                        // Without any route data the app cannot plan; say it plainly instead of "updating".
                        // The notice is also the way out: a tap asks for the data again.
                        Button { Haptics.selection(); model.retry() } label: {
                            Label(live.text("無法取得路線資料 · 點一下重試"), systemImage: "arrow.clockwise")
                                .liveFont(.caption, weight: .semibold).padding(12).frame(minHeight: 44)
                        }
                            .buttonStyle(PhonePressStyle()).foregroundStyle(.primary)
                            .background(.regularMaterial, in: live.shape(.label))
                            .accessibilityIdentifier("route-data-retry")
                            .padding(.top, 96 * CGFloat(live.appearance.spacingScale)).padding(.horizontal, 16 * CGFloat(live.appearance.spacingScale))
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: model.metadata.routes.isEmpty && model.loadError != nil)
            }
            .onChange(of: geometry.size.height, initial: true) { _, height in
                if abs(viewportHeight - height) > 1 { viewportHeight = height }
            }
        }
    }

    @ViewBuilder private var topChrome: some View {
        VStack(spacing: 10) {
        if showsBanner {
            Group {
                if stationWalk.isActive { StationWalkBanner(navigation: stationWalk) }
                else { JourneyInstructionBanner(model: model, planner: planner) }
            }
                // Stacked at accessibility sizes, the banner's spacers grew with the screen: it ran down
                // over the trip card and its 結束 button. The banner is only ever as tall as its text.
                .fixedSize(horizontal: false, vertical: true)
                .background { GeometryReader { banner in Color.clear.preference(key: InstructionBannerHeightKey.self, value: banner.size.height) } }
                .transition(.move(edge: .top).combined(with: .opacity))
        }
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                SourceStatusView(snapshot: model.snapshot, arrivalFeed: model.busArrivals, positionsNeeded: model.visibleBusDataNeeds.positions,
                                 arrivalsNeeded: model.visibleBusDataNeeds.arrivals, mapSlow: model.mapSlow) {
                    if model.loadError != nil { model.retry() }
                    else { Task { await model.refresh() } }
                }
                // Live train positions are Pro; where the metro matters, a free user can take a look.
                if !model.hasProAccess, metroInView, !stationWalk.isActive {
                    LiveTrainsChip(model: model)
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topLeading)))
                }
                if model.cityFleetMode, planner.selected == nil, !stationWalk.isActive {
                    Label(AppText.text("全城 %@", model.cityVehicles.count), systemImage: "globe.asia.australia.fill")
                        .liveFont(.subheadline, weight: .semibold).monospacedDigit()
                        .padding(.horizontal, 14 * CGFloat(live.appearance.spacingScale)).frame(minHeight: 40)
                        .phoneGlass(in: Capsule())
                        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topLeading)))
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { topNotes = $0 }
            Spacer(minLength: 0)
            MapControlStack(model: model, location: location, showsCityFleet: planner.selected == nil && !stationWalk.isActive,
                            showsLocation: !routeMapPreview, sheetSpace: sheetSpace) {
                showInformation = true
            }
        }
        }
        .overlay(alignment: .bottom) {
            ProNoteBanner(model: model).padding(.top, 8).offset(y: 64).padding(.horizontal, 2)
        }
        .padding(.horizontal, 16 * CGFloat(live.appearance.spacingScale)).padding(.top, 8 * CGFloat(live.appearance.spacingScale))
        .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: model.cityFleetMode)
        .animation(reduceMotion ? nil : InterfaceMotion.content, value: model.proNote)
        .animation(reduceMotion ? nil : .spring(response: 0.44, dampingFraction: 0.88), value: showsBanner)
        .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: !model.hasProAccess && metroInView && !stationWalk.isActive)
    }

    /// What decides which capsule is on the map, so one slides away as the next arrives.
    private var capsuleState: String {
        [model.selectedRouteID ?? "", model.selectedVehicleID ?? "", model.selectedStationID ?? "", planner.selectedID ?? "",
         String(model.selectedVehicle == nil), String(showDetails), String(showSearch), String(stationWalk.isActive), String(planner.started)]
            .joined(separator: "|")
    }

    @ViewBuilder private var selectionCapsules: some View {
        if !stationWalk.isActive, !showDetails, !showSearch, !planner.started, planner.selected == nil, model.selectedVehicleID == nil, model.selectedStationID == nil, let route = model.selectedRoute {
            HStack(spacing: 10) {
                RouteBadge(name: model.selectedRouteName ?? route.localizedName, tintName: route.name, compact: true)
                Text(route.towardLabel(direction: model.direction)).liveFont(.subheadline, weight: .medium).lineLimit(1)
                Spacer(minLength: 0)
                if model.routeDirections.count > 1 {
                    Button { model.switchDirection() } label: {
                        Image(systemName: "arrow.left.arrow.right").frame(width: 44, height: 44).symbolBounce(model.direction)
                    }
                        .accessibilityLabel(AppText.text("切換路線方向"))
                }
                Button { showDetails = true } label: {
                    Label(route.mode == .bus ? String(model.routeVehicles().filter { $0.hasReliablePosition(at: Date()) }.count) : AppText.text("列車"), systemImage: route.mode.symbol)
                        .liveFont(.subheadline, weight: .medium).monospacedDigit().frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel(AppText.text("查看此路線公車")).accessibilityIdentifier("route-map-vehicles")
            }.padding(.leading, 10).padding(.trailing, 8).phoneGlass(in: Capsule())
                .padding(.leading, 16 * CGFloat(live.appearance.spacingScale)).padding(.trailing, 76)
                .padding(.top, 60 * CGFloat(live.appearance.spacingScale))
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
        if model.selectedVehicleID != nil, model.selectedVehicle == nil {
            Button { showDetails = true } label: {
                Label(live.text("此車目前沒有定位 · 查看路線車輛"), systemImage: "location.slash")
                    .liveFont(.subheadline).padding(.horizontal, 14 * CGFloat(live.appearance.spacingScale)).padding(.vertical, 12 * CGFloat(live.appearance.spacingScale))
            }
            .phoneGlass(in: Capsule()).padding(.leading, 16).padding(.trailing, 76).padding(.top, 60 * CGFloat(live.appearance.spacingScale) + bannerOffset)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    private var bottomChrome: some View {
    VStack(spacing: 0) {
        Spacer()
    PhoneGlassGroup {
    VStack(spacing: 10) {
        if let message = location.message, !hasSelection {
            Text(live.text(message)).liveFont(.caption).padding(.horizontal, 14).padding(.vertical, 9)
                .phoneGlass(in: Capsule())
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
        Group {
        if stationWalk.isActive {
            StationWalkingDock(model: model, navigation: stationWalk)
        } else if planner.started {
            if let suggestion = model.visibleJourneySuggestion {
                JourneyAlternativePrompt(model: model, suggestion: suggestion)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if let lapsed = model.lapsedOffer {
                Text(lapsed).liveFont(.subheadline, weight: .medium).padding(.horizontal, 16).padding(.vertical, 11)
                    .phoneGlass(in: Capsule())
                    .accessibilityIdentifier("journey-alternative-lapsed")
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            VoiceChatButton(chat: model.voiceChat)
            if dynamicTypeSize.isAccessibilitySize {
                // At accessibility sizes the card would grow over the instruction banner; it scrolls
                // within the space below the banner instead.
                ScrollView {
                    JourneyGuideCard(model: model, planner: planner) { showJourneyItinerary = true; journeyDetent = .large; showJourney = true }
                }
                .scrollBounceBehavior(.basedOnSize)
                .defaultScrollAnchor(.bottom)
                .frame(maxHeight: max(220, viewportHeight - bannerOffset - 72 * CGFloat(live.appearance.spacingScale)))
                .clipShape(live.shape(.card))
            } else {
                JourneyGuideCard(model: model, planner: planner) { showJourneyItinerary = true; journeyDetent = .large; showJourney = true }
            }
        }
        }
        .smoothChanges(planner.currentStep)
        .smoothChanges(planner.started)
        .smoothChanges(model.journeySuggestion?.id)
        .smoothChanges(model.lapsedOffer)
        .smoothChanges(planner.selectedID)
        .smoothChanges(model.language)
        if let reminder = departures.current, DepartureNotice.shows(leave: reminder.leave, now: Date()), !hasSelection, planner.selected == nil, !stationWalk.isActive {
            DepartureReminderCard(reminder: reminder, open: { model.openDepartureReminder() }, cancel: { departures.cancel() })
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
        if let bike = model.selectedBikeStation, !hasSelection {
            BikeStationCard(model: model, station: bike,
                            distance: location.usableCoordinate.map { $0.distance(to: bike.coordinate) },
                            close: { model.selectedBikeStationID = nil }, returning: model.selectedBikeStationReturning)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        } else if let place = model.tappedPlace, !hasSelection {
            MapPlaceCard(place: place, distance: location.usableCoordinate.map { $0.distance(to: place.coordinate) },
                         route: { routeToPlace(place) }, close: { model.tappedPlace = nil })
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        } else if !nearbyStations.isEmpty, let position = location.usableCoordinate {
            NearbyStationChips(model: model, stations: nearbyStations, position: position)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
        if planner.selected == nil && !stationWalk.isActive {
            // Saved shortcuts stay usable after Pro ends; only saving new ones and preferences need Pro.
            if !hasSelection, !commutes.journeys.isEmpty {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:8) {
                        ForEach(commutes.journeys) { saved in
                            Button {
                                Haptics.selection(); model.previewSavedJourney(saved); showJourneyItinerary = false
                                journeyDetent = journeyPreviewDetent; showJourney = true
                            } label: {
                                Label(saved.title,systemImage:saved.symbol).liveFont(.subheadline,weight:.semibold)
                                    .padding(.horizontal,14).frame(minHeight:44)
                            }.buttonStyle(MapActionStyle()).accessibilityIdentifier("commute-shortcut-"+saved.id.uuidString)
                        }
                    }
                }.accessibilityIdentifier("commute-shortcuts")
            }
            HomeSearchRow(model: model, hasSelection: hasSelection,
                          search: { showJourneyItinerary = false; journeyDetent = .large; showJourney = true },
                          browse: openBrowse,
                          voice: microphone)
        }
    }
    }
    .background {
        GeometryReader { controls in Color.clear.preference(key: MapBottomControlsHeightKey.self, value: controls.size.height) }
    }
    }
    .padding(.horizontal, 16 * CGFloat(live.appearance.spacingScale)).padding(.bottom, 10 * CGFloat(live.appearance.spacingScale))
    .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: nearbyStations.map(\.id))
    .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: model.tappedPlace)
    .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: model.selectedBikeStationID)
    .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: location.message)
    .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: commutes.journeys.map(\.id))
    .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: departures.current)
    }

    /// A tapped place becomes the trip destination, like Apple Maps' Directions button.
    /// The home microphone: the voice conversation, which Pro riders talk things through with (others
    /// see the plans). Planning from one sentence lives in the search box's own small microphone.
    private var microphone: (() -> Void)? {
        VoiceConversation.available ? { model.voiceChat.start() } : nil
    }

    private func routeToPlace(_ place: MapPlaceSelection) {
        model.tappedPlace = nil
        planner.setDestination(TravelPlace(name: place.name, address: "", coordinate: place.coordinate, englishName: place.englishName),
                               metadata: model.metadata, currentLocation: location.usableCoordinate)
        showJourneyItinerary = false
        journeyDetent = planner.origin == nil ? .large : journeyPreviewDetent
        showJourney = true
    }


    private var presentedMap: some View {
        mapContent
        .tint(Color(accentInk: live.appearance.accentColor))
        .onPreferenceChange(MapBottomControlsHeightKey.self) { height in if height > 0, abs(height - bottomControlsHeight) > 0.5 { bottomControlsHeight = height } }
        .onPreferenceChange(InstructionBannerHeightKey.self) { height in if abs(height - bannerHeight) > 0.5 { bannerHeight = height } }
        .onChange(of: purchases.hasPro) { _,_ in model.applyPersonalPreferences() }
        .onChange(of: commutes.preference) { _,_ in model.applyPersonalPreferences() }
        .sheet(isPresented: $showSearch, onDismiss: { model.stationBrowsing = false; restoreJourneyMap() }) {
            TransitPanel(model: model, location: location, showInformation: $showInformation, browseOnly: !hasTransitSelection)
                .sheet(isPresented: $model.showingProPlans) { ProPurchaseView(purchases: model.purchases) }
                .modifier(TransitSheetHeights(showing: hasTransitSelection ? .selection : model.mode == .stops ? .stops : .search, height: sheetHeight))
                .presentationBackgroundInteraction(.enabled(upThrough: .height(390)))
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(30).modifier(TripSheetBackground())
        }
        .sheet(isPresented: $showDetails, onDismiss: restoreJourneyMap) {
            TransitPanel(model: model, location: location, showInformation: $showInformation)
                .sheet(isPresented: $model.showingProPlans) { ProPurchaseView(purchases: model.purchases) }
                .modifier(TransitSheetHeights(showing: .selection, height: sheetHeight))
                .presentationBackgroundInteraction(.enabled(upThrough: .height(520)))
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(30).modifier(TripSheetBackground())
        }
        .sheet(isPresented: $showJourney, onDismiss: {
            if pendingJourneyDetail { pendingJourneyDetail = false; showDetails = true }
        }) {
            JourneyPlanningView(model: model, planner: planner, location: location,
                                showingItinerary: $showJourneyItinerary,
                                compact: journeyDetent != .large && journeyDetent != .height(560),
                                expand: { withAnimation(reduceMotion ? nil : InterfaceMotion.panel) { journeyDetent = .large } },
                                collapse: { withAnimation(reduceMotion ? nil : InterfaceMotion.panel) { journeyDetent = journeyPreviewDetent } })
                .environment(\.dynamicTypeSize, dynamicTypeSize)
                .sheet(isPresented: $model.showingProPlans) { ProPurchaseView(purchases: model.purchases) }
                .modifier(JourneySheetHeights(preview: planner.destination == nil || planner.started ? nil : journeyPreviewDetent, detent: $journeyDetent))
                .presentationBackgroundInteraction(.enabled(upThrough: .height(560)))
                .presentationContentInteraction(.scrolls)
                .presentationDragIndicator(.visible).presentationCornerRadius(30).modifier(TripSheetBackground())
                .interactiveDismissDisabled(!planner.started && planner.destination != nil)
                .background {
                    GeometryReader { panel in Color.clear.preference(key: JourneyPanelHeightKey.self, value: panel.size.height) }
                }
                .onPreferenceChange(JourneyPanelHeightKey.self) { height in
                    // Applied after the layout pass that measured it, so the map's inset never changes
                    // inside the sheet's own layout.
                    guard height > 0, abs(height - journeyPanelHeight) > 1 else { return }
                    DispatchQueue.main.async { if abs(height - journeyPanelHeight) > 1 { journeyPanelHeight = height } }
                }
        }
        .sheet(isPresented: $showInformation) { AppInformationView(model: model).opensFromSource("settings", in: sheetSpace) }
        .onChange(of: model.resumeJourneyRequested) { _, requested in
            guard requested else { return }
            model.resumeJourneyRequested = false
            showInformation = false; showDetails = false; showSearch = false
            showJourney = false; showJourneyItinerary = false; pendingJourneyDetail = false
            restoreJourneyMap()
        }
        .bikeStationDetails(model: model, active: hasSelection && !showJourney && !showDetails && !showSearch && !showInformation)
        .sheet(isPresented: $model.showingProPlans) { ProPurchaseView(purchases: model.purchases) }
        // A sentence said to Siri opens the route panel, which understands and plans it.
        .onReceive(NotificationCenter.default.publisher(for: AssistantLaunch.notification)) { _ in takeAssistantLaunch() }
        // The home mic opens the voice screen over the map; the route panel follows with the result.
        .modifier(HomeVoiceHost(session: model.assistant, enabled: !showJourney && !showDetails && !showSearch && !showInformation) { forSheet in
            showJourneyItinerary = false
            journeyDetent = forSheet || planner.destination == nil ? .large : journeyPreviewDetent
            showJourney = true
        })
        .onAppear { takeAssistantLaunch() }
        // The voice conversation: opened by the Pro microphone, 問一下 while navigating, or Siri.
        .modifier(VoiceChatHost(chat: model.voiceChat, openRoutes: {
            showInformation = false; showDetails = false; showSearch = false
            showJourneyItinerary = false; journeyDetent = planner.destination == nil ? .large : journeyPreviewDetent; showJourney = true
        }, showNavigation: {
            showJourney = false; showDetails = false; showSearch = false
        }))
        .onReceive(NotificationCenter.default.publisher(for: VoiceChatLaunch.notification)) { _ in
            if VoiceChatLaunch.take() { showInformation = false; model.voiceChat.start() }
        }
        .onAppear { if VoiceChatLaunch.take() { model.voiceChat.start() } }
        .onChange(of: model.showSavedJourneyRequested) { _, requested in
            guard requested else { return }
            model.showSavedJourneyRequested = false
            showInformation = false
            // Present the route panel once the Settings sheet has finished dismissing.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                showJourneyItinerary = false; journeyDetent = journeyPreviewDetent; showJourney = true
            }
        }
        .sheet(isPresented: $model.showingArrivingVehicles) {
            if let ride = planner.activeRide { VehicleArrivalsView(model: model, ride: ride) }
        }
    }

    /// Between sunset and sunrise a trip on the map switches to dark colours and the dark
    /// basemap, so the screen does not glare on a night bus. The rider can turn this off.
    private var nightDark: Bool {
        model.nightNavigation && sunDown && (planner.started || stationWalk.isActive) && NightNavigation.allowed
    }

    var body: some View {
        presentedMap
        // Set on the windows rather than with preferredColorScheme, whose return to the system
        // appearance is unreliable once it has forced dark; this covers sheets as well.
        .onChange(of: nightDark, initial: true) { _, dark in
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                for window in scene.windows { window.overrideUserInterfaceStyle = dark ? .dark : .unspecified }
            }
        }
        .task(id: planner.started || stationWalk.isActive) {
            // Checked once a minute while navigating, so a trip that runs past sunset darkens.
            guard planner.started || stationWalk.isActive else { sunDown = false; return }
            while !Task.isCancelled {
                sunDown = Daylight.isNight(at: Date(), coordinate: location.usableCoordinate ?? .serviceCenter)
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onChange(of: planner.planning || planner.checkingWalks, initial: true) { _, comparing in
            fitPanel(planner.options.count, settled: !comparing)
        }
        .onChange(of: planner.options.count) { _, count in fitPanel(count, settled: !planner.planning && !planner.checkingWalks) }
        .onChange(of: journeyPreviewDetent) { before, after in
            planner.panelMoved()
            if journeyDetent == before { journeyDetent = after }
        }
        .onChange(of: location.revision, initial: true) { before, after in
            if before == after {
                model.updateWalkingLocation()
                model.anchorBoardedVehicle()
            }
            if let position = location.usableCoordinate { planner.locationArrived(position, metadata: model.metadata) }
            if model.userMapMode != .free, let position = location.displayCoordinate, lastLocationFocus != position {
                lastLocationFocus = position; model.focusMap(.userLocation)
            }
            if let position = location.displayCoordinate, position.isInTaiwan, !hasSelection,
               model.userMapMode == .free, !model.cityFleetMode, !model.stationBrowsing, !model.mapWasMoved, lastLocationFocus != position {
                lastLocationFocus = position; model.focusMap(.coordinate(position))
            }
        }
        .onChange(of: planner.mapRevision) { _, _ in
            guard !stationWalk.isActive else { return }
            // While the voice screen is up it opens the panel itself, after its check mark.
            if planner.selected != nil, !planner.started, !showJourney, !showDetails, !showSearch, !pendingJourneyDetail,
               !model.assistant.voiceActive {
                showJourneyItinerary = false; journeyDetent = journeyPreviewDetent; showJourney = true
            }
            if planner.selected != nil, model.cityFleetMode { model.leaveCityForJourney() }
            let coordinates = planner.mapCoordinates
            let userChangedJourney = lastJourneyOptionID != planner.selectedID || lastJourneyStep != planner.currentStep
            lastJourneyOptionID = planner.selectedID; lastJourneyStep = planner.currentStep
            if !showDetails && !pendingJourneyDetail && !(showSearch && hasTransitSelection),
               userChangedJourney || model.userMapMode == .free {
                let sameVehicle = model.selectedVehicle.map { bus in
                    planner.activeRide.map { model.metadata.canServe($0, vehicle: bus) } == true
                } == true || model.hasConfirmedOnboardFollow
                let sameTrain = model.metroTrain(model.selectedTrainID).map { report in
                    planner.activeRide.map { model.metadata.metro.canServe($0, patternID: report.patternID, direction: report.direction, destinationStationID: report.destinationStationID) } == true
                } ?? (model.scheduledTrain(model.selectedTrainID) != nil)
                if let index = planner.leftCar, model.walkingMapIndex == index {
                    // Out of the car: the station is what matters now, not the road that led to it.
                    model.clearWalkingMap()
                    if !model.mapWasMoved { model.focusMap(.journey(coordinates)) }
                } else if let index = model.walkingMapIndex, !userChangedJourney,
                   planner.selected?.walks.indices.contains(index) == true {
                    if !model.mapWasMoved { model.showWalkOnMap(index) }
                } else if model.walkingMapIndex != nil, case .ride = planner.currentStep, sameVehicle, let bus = model.selectedVehicle {
                    model.clearWalkingMap(); model.following = model.beginFollowing(bus.id); model.focusMap(.vehicle(bus.id))
                } else if (!planner.started && userChangedJourney) || (!sameVehicle && !sameTrain) {
                    model.clearWalkingMap()
                    model.clearSelection()
                    if !coordinates.isEmpty, userChangedJourney || !model.mapWasMoved { model.focusMap(.journey(coordinates)) }
                }
            }
#if DEBUG
            model.markJourneyPreviewReady()
            if ProcessInfo.processInfo.arguments.contains("--preview-destination"), planner.selected != nil {
                showJourney = !planner.started
                journeyDetent = ProcessInfo.processInfo.arguments.contains("--preview-journey-expanded") || model.language == .english ? .large : .height(560)
            }
#endif
        }
        .onChange(of: model.walkingMapIndex) { _, index in
            model.updateWalkingLocation()
            if index != nil {
                pendingJourneyDetail = false; showDetails = false; showSearch = false
                if planner.started { showJourney = false }
                else { showJourneyItinerary = false; journeyDetent = journeyPreviewDetent; showJourney = true }
            }
        }
        .onChange(of: showDetails) { _, visible in
            if !visible, !pendingJourneyDetail, !showSearch, planner.selected != nil, !planner.started {
                showJourneyItinerary = false; journeyDetent = journeyPreviewDetent; showJourney = true
            }
        }
        .onChange(of: stationWalk.isActive) { _, active in
            if active {
                stationWalkReturnDetails = showDetails; stationWalkReturnSearch = showSearch
                showDetails = false; showSearch = false; showJourney = false
            } else {
                showDetails = stationWalkReturnDetails; showSearch = stationWalkReturnSearch
            }
        }
        .onChange(of: stationWalk.routeRevision) { _, _ in
            model.updateWalkingLocation()
            if !model.mapWasMoved { model.showStationWalkOverview() }
        }
        .onChange(of: planner.currentStep) { _, _ in model.updateWalkingLocation() }
        .onChange(of: hasSelection) { _, selected in if selected { model.tappedPlace = nil; model.selectedBikeStationID = nil } }
        .onChange(of: planner.walkingRouteRevision) { _, _ in
            if let index = model.activeWalkingIndex, !model.mapWasMoved {
                model.focusMap(.journey(planner.walkingCoordinates(at: index)))
            }
        }
        .onChange(of: model.loading) { _, loading in
            if !loading, planner.destination != nil, planner.options.isEmpty { planner.plan(metadata: model.metadata) }
        }
        .onChange(of: model.mapDismissRevision) { _, _ in
            // In the stop search the station goes back to the list it came from; otherwise its sheet closes.
            if showSearch { model.returnToBrowse() } else {
                // A tapped train takes the station's place.
                let train = model.scheduledTrain(model.selectedTrainID)?.id
                model.clearSelection(); showDetails = false
                if let train { model.selectedTrainID = train }
            }
        }
        .onChange(of: model.selectionRevision) { _, _ in
            let wasShowingDetails = showDetails
            selectionOverlay.update(nil)
            if showJourney { showDetails = false; pendingJourneyDetail = true; showJourney = false }
            else if showSearch {
                withAnimation(reduceMotion ? nil : InterfaceMotion.panel) { model.sheetDetent = .height(330) }
            }
            else { showDetails = planner.started || wasShowingDetails }
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--preview-details") { showDetails = true }
#endif
        }
#if DEBUG
        .onChange(of: model.query) { _, value in
            if ProcessInfo.processInfo.arguments.contains("--preview-route-search") { model.sheetDetent = .large; showSearch = true }
        }
        .onChange(of: model.mode) { _, _ in
            if ProcessInfo.processInfo.arguments.contains("--preview-route-search") { model.sheetDetent = .large; showSearch = true }
        }
        .onChange(of: model.loading) { _, loading in
            if !loading && ProcessInfo.processInfo.arguments.contains("--preview-journey-search") { showJourney = true }
        }
#endif
    }

    private func takeAssistantLaunch() {
        guard let text = AssistantLaunch.take() else { return }
        model.pendingAssistantRequest = text
        showInformation = false; showDetails = false; showSearch = false
        showJourneyItinerary = false; journeyDetent = .large; showJourney = true
    }
    private func restoreJourneyMap() {
        guard !stationWalk.isActive, planner.selected != nil else { return }
        if model.hasConfirmedOnboardFollow, model.selectedVehicle == nil { return }
        if planner.started, case .ride = planner.currentStep, let ride = planner.activeRide,
           let bus = model.onboardVehicle(for: ride), model.selectedVehicleID != bus.id {
            model.trackApproachingVehicle(bus, userInitiated: false); return
        }
        if let index = model.walkingMapIndex {
            let relevantBus = model.selectedVehicle.map { bus in
                planner.activeRide.map { model.metadata.canServe($0, vehicle: bus) } == true
            } ?? false
            if !relevantBus { model.clearSelection() }
            model.showWalkOnMap(index); return
        }
        if let bus = model.selectedVehicle, let ride = planner.activeRide,
           model.metadata.canServe(ride, vehicle: bus) {
            if model.following { model.focusMap(.vehicle(bus.id)) }
        } else {
            model.clearSelection()
            let coordinates = planner.mapCoordinates
            if !coordinates.isEmpty { model.focusMap(.journey(coordinates)) }
        }
    }
    private func openBrowse(_ mode: BrowseMode) {
        model.clearSelection(); model.query = ""; model.mode = mode
        if mode == .stops { model.beginStationBrowsing() }
        else { model.stationBrowsing = false; model.sheetDetent = .large }
        showSearch = true
    }
}

/// The trip sheet's material. On iOS 17 a material presentation background on this sheet, which
/// holds a navigation stack, had UIKit hand the sheet new traits on every layout pass, so the
/// itinerary never finished opening (found by leaving each part of the sheet out in turn). There
/// the sheet keeps the system's own background.
private struct TripSheetBackground: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18.0, *) { content.presentationBackground(.regularMaterial) } else { content }
    }
}

private struct InstructionBannerHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct MapBottomControlsHeightKey: PreferenceKey {
    // Views that report no height count as the default, so anything above zero hides a smaller real height:
    // the home map was framed as if a 210-point panel covered it.
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct JourneyPanelHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Apple Maps shows nothing while data is healthy. The status capsule only
/// appears for the first load, a delay or a failed request, and retries on tap.
struct SourceStatusView: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    let snapshot: TransitSnapshot
    let arrivalFeed: EstimateFeed
    let positionsNeeded: Bool
    let arrivalsNeeded: Bool
    let mapSlow: Bool
    let refresh: () -> Void
    static var clockStyle: Date.FormatStyle {
        Date.FormatStyle(date: .omitted, time: .shortened,
            locale: AppLanguage.current.locale, timeZone: TimeZone(identifier: "Asia/Taipei")!)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let current = BusDataStatus.evaluate(snapshot, positions: positionsNeeded, arrivals: arrivalsNeeded,
                                                 at: timeline.date, arrivalFeed: arrivalFeed)
            ZStack(alignment: .topLeading) {
            if let status = current {
                let waiting = status.state == .updating
                let age = status.updatedAt.map { timeline.date.timeIntervalSince($0) }
                Button(action: refresh) {
                    HStack(spacing: 7) {
                        // A static dot: a spinner would animate for as long as data is unavailable.
                        // Loading stays quiet; data that is actually late says so, with its age, and
                        // a tap retries. An old position is never presented as merely "updating".
                        Circle().fill(waiting ? Color.secondary : Color.orange).frame(width: 7, height: 7)
                        if dynamicTypeSize.isAccessibilitySize {
                            Label(AppText.text(waiting ? "更新中" : "稍後更新"), systemImage: status.source == .arrivals ? "clock" : "bus.fill")
                                .liveFont(.caption, weight: .semibold).fixedSize(horizontal: false, vertical: true)
                        } else { Text(label(status)).liveFont(.subheadline, weight: .semibold) }
                        if !dynamicTypeSize.isAccessibilitySize, !waiting, let age, age >= 120 {
                            Text(AppText.text("· %@ 分鐘前", Int(age / 60))).liveFont(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 14 * CGFloat(live.appearance.spacingScale)).frame(minHeight: 48)
                    .phoneGlass(in: Capsule())
                }
                .buttonStyle(PhonePressStyle()).foregroundStyle(.primary)
                .accessibilityIdentifier("bus-data-status")
                .accessibilityLabel(label(status))
                .accessibilityHint(AppText.text("點一下重新取得定位與到站資料"))
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topLeading)))
            } else if mapSlow {
                HStack(spacing: 7) {
                    Circle().fill(Color.secondary).frame(width: 7, height: 7)
                    Text(AppText.text("地圖載入中，網路較慢")).liveFont(.subheadline, weight: .semibold)
                }
                .padding(.horizontal, 14 * CGFloat(live.appearance.spacingScale)).frame(minHeight: 48).phoneGlass(in: Capsule())
                .accessibilityElement(children: .combine).accessibilityIdentifier("map-loading-status")
                .transition(.opacity)
            }
            }
            // Keyed on what the capsule says, not its age, so the clock ticking does not animate it.
            .animation(InterfaceMotion.reduced(systemReduceMotion) ? nil : InterfaceMotion.chrome,
                       value: (current.map { "\($0.source)\($0.state)" } ?? "") + (mapSlow ? "map" : ""))
        }
    }
    private func label(_ status: BusDataStatus) -> String {
        switch (status.source, status.state) {
        case (.positions, .updating): return AppText.text("公車位置更新中")
        case (.arrivals, .updating): return AppText.text("到站時間更新中")
        case (.both, .updating): return AppText.text("公車資料更新中")
        case (.positions, .delayed): return AppText.text("公車位置稍後更新 · 重試")
        case (.arrivals, .delayed): return AppText.text("到站時間稍後更新 · 重試")
        case (.both, .delayed): return AppText.text("公車資料稍後更新 · 重試")
        }
    }
}

/// Apple Maps-style place card: what was tapped, how far it is, and one tap to get there.
private struct MapPlaceCard: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.colorScheme) private var colorScheme
    let place: MapPlaceSelection
    let distance: Double?
    let route: () -> Void
    let close: () -> Void
    private var category: (name: String, symbol: String, hex: String, darkHex: String, classes: [String])? {
        NativeBusMap.Coordinator.placeCategory(place.kind)
    }
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: category?.symbol ?? "mappin").liveFont(.subheadline, weight: .semibold).foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Circle().fill(Color(liveHex: colorScheme == .dark ? category?.darkHex ?? "#A7B3C6" : category?.hex ?? "#6E7C91")))
            VStack(alignment: .leading, spacing: 2) {
                Text(place.localizedName).liveFont(.headline, weight: .semibold).lineLimit(2).minimumScaleFactor(0.85)
                Text([category.map { live.text(Self.categoryNames[$0.name] ?? "地點") } ?? live.text("地點"),
                      distance.map { distanceLabel($0) }].compactMap { $0 }.joined(separator: " · "))
                    .liveFont(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(action: route) {
                Label(live.text("路線"), systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                    .liveFont(.subheadline, weight: .semibold).labelStyle(.titleAndIcon)
                    .padding(.horizontal, 14).frame(minHeight: 44)
            }
            .buttonStyle(MapActionStyle(prominent: true, tint: MapChrome.go))
            .accessibilityIdentifier("place-card-route")
            Button(action: close) { CloseGlyph() }.buttonStyle(.plain).accessibilityLabel(live.text("關閉"))
        }
        .padding(.leading, 12).padding(.trailing, 0).padding(.vertical, 10)
        .phoneGlass(in: live.shape(.panel))
        .accessibilityElement(children: .contain).accessibilityIdentifier("place-card")
    }
    static let categoryNames: [String: String] = [
        "poi-food": "餐廳", "poi-cafe": "咖啡廳", "poi-shop": "商店", "poi-grocery": "超市", "poi-health": "醫療",
        "poi-education": "學校", "poi-park": "公園", "poi-culture": "文化景點", "poi-lodging": "住宿",
        "poi-service": "公共服務", "poi-worship": "宗教場所", "poi-rail": "車站"
    ]
}

/// The nearest stops, each with the thing a rider opens a bus app for: which bus comes next, and when.
private struct NearbyStationChips: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    let stations: [Station]
    let position: Coordinate
    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { timeline in
            let largeText = dynamicTypeSize.isAccessibilitySize
            let shown = largeText ? Array(stations.prefix(1)) : stations
            let arrivals = shown.map { model.nextArrival(at: $0, date: timeline.date) }
            (largeText ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, station in chip(station, next: arrivals[index]) }
            }
        }
    }
    private func chip(_ station: Station, next: (route: BusRoute, seconds: Int, label: String)?) -> some View {
        let distance = distanceLabel(position.distance(to: station.coordinate))
        let wait = next?.label ?? EstimateFeed.label(nil)
        let shortWait = wait.replacingOccurrences(of: "分鐘", with: "分")
        // One line under the name: which side of the road, then the next bus, or how far when none is due.
        let place = station.mode != .bus ? model.metroLines(at: station) : live.language == .english ? station.bearing : station.localizedBearing
        return Button { model.selectStation(station) } label: {
            HStack(spacing: 8) {
                Image(systemName: station.mode.symbol).liveFont(.caption, weight: .semibold)
                    .foregroundStyle(RouteTint.color(for: ""))
                    .frame(width: 28, height: 28)
                    .background(Circle().strokeBorder(RouteTint.color(for: ""), lineWidth: 1.6))
                VStack(alignment: .leading, spacing: 2) {
                    // One name and a short bearing: the chip is half a phone wide.
                    Text(station.localizedName).liveFont(.subheadline, weight: .semibold).lineLimit(1).minimumScaleFactor(0.8)
                    HStack(spacing: 4) {
                        if !place.isEmpty { Text(place).foregroundStyle(.secondary) }
                        if let next {
                            Text(next.route.localizedName).fontWeight(.semibold).foregroundStyle(RouteTint.ink(for: next.route.name))
                            // The time is what the chip is for: it is never the part cut short.
                            Text(shortWait).fontWeight(.semibold).monospacedDigit().liveNumericText(shortWait, countsDown: true)
                                .fixedSize().layoutPriority(1)
                        } else { Text(distance).foregroundStyle(.secondary).monospacedDigit() }
                    }.liveFont(.footnote).lineLimit(1).minimumScaleFactor(0.75)
                }
                Spacer(minLength: 0)
            }.padding(.leading, 10).padding(.trailing, 10).padding(.vertical, 8 * CGFloat(live.appearance.spacingScale))
                .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(PhonePressStyle()).foregroundStyle(.primary).phoneGlass(in: live.shape(.panel))
        .accessibilityIdentifier("nearby-station-" + station.id)
        .accessibilityLabel(AppText.text("附近站牌 %@ %@，直線距離 %@", station.localizedName, station.localizedBearing, distance)
                            + (next.map { ", " + $0.route.localizedName + " " + wait } ?? ""))
    }
}

/// Apple Maps keeps one search field at the bottom of the map. Stops and the
/// route keypad sit beside it; a selection adds follow and close controls.
private struct HomeSearchRow: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }
    @ObservedObject var model: TransitAppModel
    let hasSelection: Bool
    let search: () -> Void
    let browse: (BrowseMode) -> Void
    /// Speak instead of type: the first thing on the home screen, like a voice assistant.
    var voice: (() -> Void)? = nil
    /// The search field and the round controls are one family of glass: as a selection shrinks
    /// the field and adds follow or close, the shapes flow into one another (iOS 26).
    @Namespace private var glassSpace
    private var accent: Color { Color(accentInk: live.appearance.accentColor) }
    /// The symbol with its name under it, as in a tab bar: a pin and a bent line alone did not say
    /// "stops" and "routes". The fixed 56-point circle keeps both at their design size.
    private func circle(_ symbol: String, _ title: String) -> some View {
        VStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium)).frame(height: 21)
            Text(title).font(.system(size: 10, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }.padding(.horizontal, 5).frame(width: 56, height: 56).contentShape(Circle())
    }
    var body: some View {
        HStack(spacing: 10) {
            Button(action: search) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").liveFont(.body, weight: .semibold).foregroundStyle(.secondary)
                    if !hasSelection {
                        Text(live.text("搜尋目的地")).liveFont(.body).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.6)
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, hasSelection ? 0 : 18 * CGFloat(live.appearance.spacingScale))
                .frame(maxWidth: hasSelection ? 56 : .infinity, minHeight: 56).frame(width: hasSelection ? 56 : nil)
                .contentShape(Capsule())
            }
            .buttonStyle(PhonePressStyle())
            .phoneGlass(in: Capsule(), id: "search", namespace: glassSpace)
            .accessibilityLabel(live.text("搜尋目的地"))
            .accessibilityIdentifier("home-destination-search")
            if !hasSelection, let voice {
                // The voice assistant: the moving colours of its own screen, as light rather than a drawn
                // button. Nothing clips or outlines it: the colour is strongest under the microphone and thins
                // out past the control's own 56 points, spilling a little onto the glass beside it. The
                // layout and the tap area stay the same circle as the other controls.
                Button {
                    Haptics.stage()
                    voice()
                } label: {
                    VoiceOrb(mood: .calm, reduceMotion: reduceMotion, compact: true, diffuse: true)
                        .frame(width: 100, height: 100).allowsHitTesting(false)
                        .frame(width: 56, height: 56)
                        .contentShape(Circle())
                }
                .buttonStyle(VoicePressStyle())
                // Under its neighbours, so the spill tints their glass instead of covering their symbols.
                .zIndex(-1)
                .accessibilityLabel(live.text("語音助理"))
                .accessibilityIdentifier("home-voice")
            }
            if hasSelection { Spacer(minLength: 0) }
            // Touching circles blend into one capsule inside the bottom glass container.
            HStack(spacing: 0) {
                if live.display.stationShortcut || hasSelection {
                    Button { browse(.stops) } label: { circle("mappin.and.ellipse", live.text("站牌")) }
                        .foregroundStyle(.primary).phoneGlass(in: Circle(), id: "stops", namespace: glassSpace)
                        .accessibilityLabel(live.text("站牌"))
                }
                // Follow and routes take turns in one slot, so they share one piece of glass.
                if let bus = model.selectedVehicle {
                    Button {
                        model.following.toggle()
                        Haptics.toggle(model.following)
                        if model.following { model.focusMap(.vehicle(bus.id)) }
                    } label: {
                        circle(model.following ? "scope" : "bus.fill", AppText.text("跟車")).symbolSwap(model.following)
                    }
                    .foregroundStyle(model.following ? accent : Color.primary)
                    .phoneGlass(in: Circle(), id: "secondary", namespace: glassSpace)
                    .accessibilityLabel(model.following ? AppText.text("停止跟車") : AppText.text("跟車"))
                } else if live.display.routeShortcut || hasSelection {
                    Button { browse(.routes) } label: { circle("point.topleft.down.to.point.bottomright.curvepath", live.text("路線")) }
                        .foregroundStyle(.primary).phoneGlass(in: Circle(), id: "secondary", namespace: glassSpace)
                        .accessibilityLabel(live.text("路線"))
                }
                if model.selectedRouteID != nil || model.selectedStationID != nil {
                    Button {
                        if model.canReturnToRouteOverview { model.returnToRouteOverview() }
                        else if model.canReturnToRouteStation { model.returnToRouteStation() }
                        else { Haptics.selection(); model.clearSelection() }
                    } label: {
                        Image(systemName: "xmark").liveFont(.subheadline, weight: .bold).frame(width: 56, height: 56).contentShape(Circle())
                    }
                    .foregroundStyle(.secondary)
                    .phoneGlass(in: Circle(), id: "close", namespace: glassSpace)
                    .accessibilityLabel(model.canReturnToRouteOverview ? AppText.text("返回路線") : model.canReturnToRouteStation ? AppText.text("返回站牌") : live.text("關閉選取"))
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
            }
        }
        .shadow(color: .black.opacity(0.08), radius: 14, y: 6)
        .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: hasSelection)
        .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: model.selectedVehicleID)
        .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: model.selectedRouteID != nil || model.selectedStationID != nil)
    }
}

/// The right-hand control stack: map settings, the city fleet and location,
/// grouped in one glass column like Apple Maps.
private struct MapControlStack: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }
    @ObservedObject var model: TransitAppModel
    @ObservedObject var location: LocationService
    let showsCityFleet: Bool
    var showsLocation = true
    /// The settings sheet grows out of the map button.
    let sheetSpace: Namespace.ID
    let showInformation: () -> Void
    private var accent: Color { Color(accentInk: live.appearance.accentColor) }
    var body: some View {
        // Each control keeps its own interactive glass, exactly as the 1.1.9
        // top bar did, without a shared glass container.
        VStack(spacing: 8) {
                Button(action: showInformation) {
                    Image(systemName: "map").liveFont(.title3).dynamicTypeSize(...DynamicTypeSize.xLarge).frame(width: MapChrome.controlSize, height: MapChrome.controlSize)
                }
                .foregroundStyle(.primary)
                .phoneGlass(in: Circle())
                .sheetSource("settings", in: sheetSpace)
                .accessibilityLabel(live.text("資料來源與地圖設定"))
                if showsCityFleet {
                    Button { model.toggleCityFleet() } label: {
                        Image(systemName: model.cityFleetMode ? "globe.asia.australia.fill" : "globe.asia.australia")
                            .liveFont(.title3).dynamicTypeSize(...DynamicTypeSize.xLarge)
                            .frame(width: MapChrome.controlSize, height: MapChrome.controlSize)
                            .symbolSwap(model.cityFleetMode).symbolBounce(model.cityFleetMode)
                    }
                    .foregroundStyle(model.cityFleetMode ? accent : Color.primary)
                    .phoneGlass(in: Circle())
                    .accessibilityIdentifier("city-fleet-toggle")
                    .accessibilityLabel(model.cityFleetMode ? AppText.text("離開全城公車") : AppText.text("查看全城公車"))
                    .accessibilityValue(model.cityFleetMode ? AppText.text("已開啟") : AppText.text("已關閉"))
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
                if showsLocation {
                    MapLocationControl(model:model,location:location)
                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
            }
            .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: showsCityFleet)
            .animation(reduceMotion ? nil : InterfaceMotion.chrome, value: showsLocation)
    }
}

private struct MapLocationControl: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }
    @ObservedObject var model: TransitAppModel
    @ObservedObject var location: LocationService
    @State private var showsSettingsPrompt = false
    private var accent: Color { Color(accentInk: live.appearance.accentColor) }
    var body: some View {
                // Without permission the button cannot follow anything; it offers Settings instead of
                // turning orange as if the map were tracking the rider.
                let denied = location.permissionDenied
                Button {
                    if denied { Haptics.selection(); showsSettingsPrompt = true }
                    else { model.cycleUserTracking() }
                } label: {
                    ZStack {
                        if location.requesting { ProgressView().transition(.opacity) }
                        else {
                            Image(systemName: denied ? "location.slash" : model.userMapMode == .heading ? "location.north.line.fill" : model.userMapMode == .north ? "location.fill" : "location")
                                .liveFont(.title3).dynamicTypeSize(...DynamicTypeSize.xLarge).symbolSwap(model.userMapMode)
                                .transition(.opacity)
                        }
                    }.frame(width: MapChrome.controlSize, height: MapChrome.controlSize)
                    .animation(reduceMotion ? nil : InterfaceMotion.content, value: location.requesting)
                }
                .foregroundStyle(denied ? Color.secondary : model.userMapMode == .free ? Color.primary : accent)
                .phoneGlass(in: Circle())
                .accessibilityIdentifier("map-location")
                .accessibilityLabel(live.text("定位與地圖方向"))
                .accessibilityValue(denied ? AppText.text("定位未開啟") : model.userMapMode == .heading ? AppText.text("手機方向") : model.userMapMode == .north ? AppText.text("北朝上") : AppText.text("自由瀏覽"))
                .accessibilityHint(denied ? AppText.text("開啟設定") : model.userMapMode == .north ? AppText.text("切換為手機方向") : AppText.text("回到目前位置並朝北"))
                .alert(AppText.text("定位未開啟"), isPresented: $showsSettingsPrompt) {
                    Button(AppText.text("開啟設定")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    Button(AppText.text("取消"), role: .cancel) {}
                } message: {
                    Text(AppText.text("在「設定」允許「一路」使用位置，就能顯示附近站牌並從目前位置規劃。也可以直接搜尋站牌或選擇出發地。"))
                }
    }
}


#if DEBUG
private struct DebugZoomPerformanceControls: View {
    private let modes = ["baseline", "no-poi", "legacy-poi", "flat-view", "3d-view", "light-tick", "old-labels", "60hz", "begin", "end"]
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(58), spacing: 4), count: 5), spacing: 4) {
            ForEach(modes, id: \.self) { mode in
                Button(mode) { NotificationCenter.default.post(name: Notification.Name("zoom-performance-control"), object: mode) }
                    .font(.system(size: 9)).frame(width: 58, height: 30)
                    .background(Color.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 5))
                    .accessibilityIdentifier("zoom-probe-" + mode).buttonStyle(.plain)
            }
        }.frame(width: 306)
    }
}
#endif

enum NightNavigation {
    /// UI tests capture fixed light and dark appearances whatever the hour, so automation
    /// leaves the system appearance alone unless a test asks for the night switch.
    static let allowed: Bool = {
#if DEBUG
        let arguments = ProcessInfo.processInfo.arguments.dropFirst()
        if arguments.contains("--test-night-navigation") { return true }
        return !arguments.contains { $0.hasPrefix("--") }
#else
        return true
#endif
    }()
}

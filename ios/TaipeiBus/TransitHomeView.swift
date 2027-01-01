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
        purchases = model.purchases; commutes = model.commutes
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
        return model.metadata.stations.values.filter { $0.coordinate.distance(to: position) <= 800 }
            .sorted { $0.coordinate.distance(to: position) < $1.coordinate.distance(to: position) }.prefix(2).map { $0 }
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
                            return ["id": option.id, "verified": option.verified, "can_start": planner.canUse(option), "label": planner.optionLabels[option.id] ?? "",
                                "transfers": max(0, option.rides.count - 1),
                                "bike_legs": option.walks.indices.filter { option.walks[$0].bike != nil },
                                "bike_ride_minutes": option.walks.compactMap { $0.bike?.ridingMinutes },
                                "modes": option.rides.map { $0.route.mode == .bus ? "bus" : $0.route.mode.isTrain ? "train" : $0.route.mode == .ferry ? "ferry" : "metro" },
                                "boarding_name": option.rides.first?.boarding.name ?? "", "ride_stop_count": option.rides.first?.stopCount ?? 0,
                                "total": timing?.totalSeconds ?? -1, "travel": timing?.travelSeconds ?? -1,
                                "walking": timing?.walkingSeconds ?? -1, "waiting": timing?.waitingSeconds ?? -1,
                                "riding": timing?.ridingSeconds ?? -1, "trip": timing?.tripSeconds ?? -1, "stranded": timing?.strandedSeconds ?? -1, "unknown": timing?.unknownWaits ?? -1,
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

// Native Liquid Glass follows system appearance and accessibility preferences on iOS 26.
// Earlier systems keep the same control shapes with the system material.
private struct PhoneGlassBackground<S: Shape>: ViewModifier {
    @Environment(\.liveSettings) private var live
    let shape: S
    /// Interactive glass reacts to touches itself, so it is only used on a single
    /// control. Groups of buttons keep plain glass and let each button take its tap.
    private let reactsToTouch: Bool
    /// Glass with an id flows out of, and back into, its neighbours in the same glass
    /// container as controls appear, leave or change size, instead of fading on its own.
    private let glassID: String?
    private let namespace: Namespace.ID?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var interactive: Bool {
#if DEBUG
        // Tap checks compare the same control with and without glass that answers touches itself.
        if ProcessInfo.processInfo.arguments.contains("--test-static-glass") { return false }
#endif
        return reactsToTouch
    }
    init(shape: S, interactive: Bool = true, glassID: String? = nil, namespace: Namespace.ID? = nil) {
        self.shape = shape; reactsToTouch = interactive; self.glassID = glassID; self.namespace = namespace
    }
    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency || live.appearance.solidSurfaces {
            content.background(Color(uiColor: .systemBackground), in: shape)
        } else if #available(iOS 26.0, *) {
            if let glassID, let namespace {
                content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
                    .glassEffectID(glassID, in: namespace)
            } else {
                content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            }
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }

}

extension View {
    func phoneGlass<S: Shape>(in shape: S, interactive: Bool = true) -> some View { modifier(PhoneGlassBackground(shape: shape, interactive: interactive)) }
    /// Glass that morphs with the other glass of its container (iOS 26) when controls come and go.
    func phoneGlass<S: Shape>(in shape: S, id: String, namespace: Namespace.ID) -> some View {
        modifier(PhoneGlassBackground(shape: shape, glassID: id, namespace: namespace))
    }
}

struct PhoneGlassGroup<Content: View>: View {
    @Environment(\.liveSettings) private var live
    private let content: Content
    private let spacing: CGFloat
    /// Glass shapes closer than `spacing` blend into one Liquid Glass surface.
    init(spacing: CGFloat = 3, @ViewBuilder content: () -> Content) { self.spacing = spacing; self.content = content() }
    @ViewBuilder var body: some View {
        if #available(iOS 26.0, *) { GlassEffectContainer(spacing: spacing) { content } }
        else { content }
    }
}

/// One spacing system for every screen, so fields, cards, chips and rows line up and breathe the
/// same way. Values are points before the live spacing scale.
enum Metrics {
    /// Side margin of a page or panel.
    static let margin: CGFloat = 16
    /// Between related controls in a group (a field and the card under it).
    static let gap: CGFloat = 12
    /// Between items inside a control (chips in a row, icon and text).
    static let tight: CGFloat = 8
    /// Before a new titled section.
    static let section: CGFloat = 24
    /// Inside a field or row, from its edge to its icon; list rows use it too so icons line up.
    static let inset: CGFloat = 14
    /// Width of the leading icon column in fields and rows.
    static let icon: CGFloat = 24
    /// Text fields and single-line controls.
    static let field: CGFloat = 52
    /// List rows with a title and a subtitle.
    static let row: CGFloat = 56
    /// Chips and small capsules; still a comfortable tap with their padding.
    static let chip: CGFloat = 36
    static let fieldRadius = MapChrome.Corner.row.rawValue
    static let cardRadius = MapChrome.Corner.panel.rawValue
}

struct PhonePressStyle: ButtonStyle {
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle()).scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(reduceMotion ? nil : InterfaceMotion.press, value: configuration.isPressed)
    }
}

/// Apple Maps shows nothing while data is healthy. The status capsule only
/// appears for the first load, a delay or a failed request, and retries on tap.
private struct SourceStatusView: View {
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

private struct TransitPanel: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @ObservedObject var model: TransitAppModel
    @ObservedObject var location: LocationService
    @Binding var showInformation: Bool
    var browseOnly = false
    @FocusState private var searchFocused: Bool
    @State private var stationResults: [Station] = []
    @State private var stationResultQuery = ""
    @State private var systemRouteKeyboard = false
    private var isBrowsing: Bool { model.selectedStationID == nil && model.selectedRouteID == nil }
    private var stationRequestKey: String { model.mode.rawValue + ":" + model.query + ":" + model.stationSearchContextKey }

    private var panelContent: some View {
        VStack(spacing: 0) {
            if !isBrowsing {
                detailHeader
            } else {
                browseHeader
            }
            if model.loading {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Label { Text(live.text("取得站牌與路線中")) } icon: { ProgressView().controlSize(.small) }
                            .liveFont(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                        LoadingRows(count: 5, label: live.text("取得站牌與路線中"))
                    }.padding(.horizontal, 16 * CGFloat(live.appearance.spacingScale))
                }
                .scrollDisabled(true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else if model.loadError != nil, model.metadata.routes.isEmpty {
                // Without route data nothing works, so say so plainly instead of "updating".
                EmptyStateView(symbol: "wifi.exclamationmark", title: live.text("暫時無法取得站牌與路線"),
                               message: live.text("請確認網路連線後重新整理。")) {
                    Button(live.text("重新整理")) { Haptics.selection(); model.retry() }.buttonStyle(.bordered)
                        .accessibilityIdentifier("browse-load-retry")
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if isBrowsing { browseResults }
                        else if let station = model.selectedStation { StationDetails(model: model, station: station) }
                        else if let vehicle = model.selectedVehicle { VehicleDetails(model: model, vehicle: vehicle) }
                        else if let route = model.selectedRoute { RouteDetails(model: model, route: route) }
                        else { browseResults }
                    }.padding(.horizontal, 18 * CGFloat(live.appearance.spacingScale)).padding(.bottom, 24 * CGFloat(live.appearance.spacingScale))
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await model.refresh() }
            }
            if isBrowsing, model.mode == .routes, !systemRouteKeyboard {
                RouteSearchKeypad(query: $model.query) { systemRouteKeyboard = true; searchFocused = true }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .padding(.top, 16 * CGFloat(live.appearance.spacingScale))
    }

    var body: some View {
        // Search and details swap as whole pages. Letting the header, list and keypad each
        // transition on their own made the old results slide over the search field mid-way.
        ZStack(alignment: .top) {
            panelContent
                .id(isBrowsing)
                .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.05)),
                                        removal: .opacity.animation(.easeIn(duration: 0.1))))
        }
        .smoothChanges(model.mode)
        .smoothChanges(systemRouteKeyboard)
        .smoothChanges(model.loading)
        .smoothChanges(isBrowsing)
        .smoothChanges(model.language)
        .onAppear {
            if browseOnly {
                searchFocused = false
#if DEBUG
                // Route screenshots do not need the simulator's first-use keyboard tutorial.
                if ProcessInfo.processInfo.arguments.contains("--preview-route-search") { searchFocused = false }
#endif
            }
        }
        .onChange(of: model.mode) { _, mode in
            searchFocused = false; model.query = ""
            if mode == .stops { model.beginStationBrowsing() }
            else { model.stationBrowsing = false; model.sheetDetent = .large }
        }
        .onChange(of: searchFocused) { _, focused in if focused { model.sheetDetent = .large } }
        .onChange(of: model.selectedStationID) { _, _ in searchFocused = false }
        .onChange(of: model.selectedRouteID) { _, _ in searchFocused = false }
        .onChange(of: model.selectedVehicleID) { _, _ in searchFocused = false }
        .task(id: stationRequestKey) { await refreshStationResults() }
    }

    @MainActor private func refreshStationResults() async {
        guard model.mode == .stops else { return }
        let query = model.query
        let results = await model.findStations(query: query)
        guard !Task.isCancelled else { return }
        let firstNearbyResults = stationResults.isEmpty && query.isEmpty && !results.isEmpty && model.stationBrowsing && !model.mapWasMoved
        stationResults = results; stationResultQuery = query
        model.stationMapResults = results
        if firstNearbyResults, let point = model.stationBrowseCenter { model.focusNearbyStations(around: point) }
    }

    private var browseTitle: String {
        switch model.mode {
        case .stops: return location.usableCoordinate?.isInTaiwan == true ? "附近站牌" : "選擇站牌"
        case .routes: return "路線"
        }
    }

    private var browseHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader {
                if model.mode == .stops {
                    HeaderButton(symbol: "location.fill", label: AppText.text("回到我附近")) { Haptics.selection(); searchFocused = false; model.browseNearMe() }
                        .accessibilityIdentifier("browse-near-me")
                }
            } title: {
                Text(live.text(browseTitle)).liveFont(.headline).lineLimit(2).minimumScaleFactor(0.8).accessibilityAddTraits(.isHeader)
            } trailing: {
                if model.mode == .stops {
                    let ready = stationResultQuery == model.query && !stationResults.isEmpty
                    HeaderButton(symbol: "map", label: AppText.text("在地圖查看站牌")) {
                        searchFocused = false; model.sheetDetent = .height(390)
                        if !model.query.isEmpty { model.focusMap(.journey(stationResults.map(\.coordinate))) }
                    }.accessibilityIdentifier("station-results-map").disabled(!ready).opacity(ready ? 1 : 0.4)
                }
                HeaderButton(symbol: "xmark", label: AppText.text("返回地圖")) { dismiss() }
            }
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                if model.mode == .routes && !systemRouteKeyboard {
                    Button { systemRouteKeyboard = true; searchFocused = true } label: {
                        Text(model.query.isEmpty ? AppText.text("搜尋路線／起訖站") : model.query)
                            .foregroundStyle(model.query.isEmpty ? Color.secondary : Color.primary)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }.accessibilityIdentifier("route-query").buttonStyle(.plain)
                } else {
                TextField(model.mode == .routes ? AppText.text("搜尋路線／起訖站") : AppText.text("搜尋站牌"), text: $model.query)
                    .focused($searchFocused).submitLabel(.search).autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { searchFocused = false }
                    .accessibilityIdentifier("transit-search-field")
                    .onAppear { if systemRouteKeyboard { searchFocused = true } }
                }
                if model.mode == .routes, systemRouteKeyboard {
                    Button { searchFocused = false; systemRouteKeyboard = false } label: {
                        Image(systemName: "number").frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel(AppText.text("路線專用鍵盤"))
                }
                if !model.query.isEmpty {
                    Button { model.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Color.secondary).frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel(live.text("清除搜尋"))
                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
            }
            .animation(InterfaceMotion.reduced(systemReduceMotion) ? nil : InterfaceMotion.content, value: model.query.isEmpty)
            .padding(.horizontal, 12 * CGFloat(live.appearance.spacingScale)).frame(minHeight: 48)
            .background(Color(uiColor: .tertiarySystemFill), in: live.shape(.row))
            Picker(AppText.text("查詢類型"), selection: $model.mode) {
                ForEach(BrowseMode.allCases) { Text(live.text($0.rawValue)).tag($0) }
            }.pickerStyle(.segmented)
            if let message = location.message { Text(live.text(message)).liveFont(.caption).foregroundStyle(.secondary) }
        }.padding(.horizontal, 18 * CGFloat(live.appearance.spacingScale)).padding(.bottom, 12 * CGFloat(live.appearance.spacingScale))
    }

    /// How often it runs, when the timetable says; otherwise where it runs between.
    private func routeSubtitle(_ route: BusRoute) -> String {
        if !(model.allRouteVariants && model.routeVariants.count > 1),
           let headway = route.servicePlans[model.direction]?.service(at: Date()).headway {
            return model.metroFrequencyLabel(headway)
        }
        var ends: [String] = []
        for direction in model.routeDirections {
            let end = route.localizedDestination(direction: direction)
            if !end.isEmpty, !ends.contains(end) { ends.append(end) }
        }
        return ends.count > 1 ? ends.joined(separator: " ⇄ ") : AppText.text("往 %@", ends.first ?? "")
    }

    /// The official metro address ("BL18 · 板南線") is Chinese only.
    private func place(of station: Station) -> String {
        if station.mode.isTrain { return model.metroLines(at: station) }
        guard live.language == .english, station.mode != .bus else { return station.localizedPlace }
        return [station.bearing, model.metroLines(at: station)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var detailHeader: some View {
        SheetHeader {
            HeaderButton(symbol: "chevron.backward",
                         label: model.canReturnToRouteOverview ? AppText.text("返回路線") : model.canReturnToRouteStation ? AppText.text("返回站牌") : live.text("返回搜尋")) {
                if model.canReturnToRouteOverview { model.returnToRouteOverview() }
                else if model.canReturnToRouteStation { model.returnToRouteStation() }
                else { Haptics.selection(); model.returnToBrowse() }
            }
        } title: {
            Text(model.selectedStation?.localizedName ?? model.selectedVehicle?.localizedRouteName ?? model.selectedRouteName ?? AppText.text("公車動態"))
                .liveFont(.headline).lineLimit(2).minimumScaleFactor(0.8).accessibilityAddTraits(.isHeader)
            if let station = model.selectedStation { Text(place(of: station)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(2) }
            else if let vehicle = model.selectedVehicle { Text(vehicle.plate).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).monospaced() }
            else if let route = model.selectedRoute { Text(routeSubtitle(route)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(1) }
        } trailing: {
            if let station = model.selectedStation {
                let saved = model.favorites.contains(station.id)
                HeaderButton(symbol: saved ? "star.fill" : "star", label: saved ? AppText.text("移除收藏站牌") : AppText.text("收藏站牌"),
                             tint: saved ? .yellow : .primary) { model.toggleFavorite(station) }
                    .symbolSwap(saved).symbolBounce(saved)
            }
            HeaderButton(symbol: "xmark", label: AppText.text("返回地圖")) { dismiss() }.accessibilityIdentifier("transit-details-close")
        }.padding(.horizontal, 16 * CGFloat(live.appearance.spacingScale)).padding(.bottom, 12 * CGFloat(live.appearance.spacingScale))
    }

    @ViewBuilder private var browseResults: some View {
        if model.mode == .stops {
            let current = stationResultQuery == model.query
            let stations = current ? stationResults : []
            // A search still running for the latest text is not an empty result.
            if stations.isEmpty, current { emptyResult }
            ForEach(stations) { station in
                if model.query.isEmpty, let first = stations.first(where: { !model.recentStationIDs.contains($0.id) && !model.favorites.contains($0.id) }), first.id == station.id {
                    Text(AppText.text("地圖附近")).liveFont(.caption, weight: .semibold).foregroundStyle(.secondary).padding(.top, 12)
                } else if model.query.isEmpty, stations.first?.id == station.id {
                    Text(AppText.text("收藏與最近查看")).liveFont(.caption, weight: .semibold).foregroundStyle(.secondary).padding(.top, 12)
                }
                Button { model.selectStation(station) } label: {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: model.favorites.contains(station.id) ? "star.fill" : model.recentStationIDs.contains(station.id) ? "clock" : station.mode == .bus ? "mappin.circle.fill" : station.mode.isTrain ? "train.side.front.car" : "tram.circle.fill")
                            .foregroundStyle(model.favorites.contains(station.id) ? Color.yellow : MapChrome.secondaryText)
                            .liveFont(.title2).frame(width: 30)
                        VStack(alignment: .leading, spacing: 5) {
                            BilingualName(station).liveFont(.body, weight: .semibold)
                            // Which side of the road tells two stops of one name apart; the address only when that is unknown.
                            let place = station.mode != .bus ? model.metroLines(at: station) : !station.localizedBearing.isEmpty ? station.localizedBearing
                                : station.address.isEmpty ? AppText.text("站牌 %@", station.id) : station.address
                            Text(place).liveFont(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if let position = location.usableCoordinate, position.isInTaiwan {
                            Text(distanceLabel(position.distance(to: station.coordinate))).liveFont(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Image(systemName: "chevron.right").liveFont(.caption, weight: .semibold).foregroundStyle(.tertiary)
                    }.padding(.vertical, 12 * CGFloat(live.appearance.spacingScale)).contentShape(Rectangle())
                }.buttonStyle(RowPressStyle()).accessibilityIdentifier("station-result-" + station.id)
                Divider()
            }
        } else if model.mode == .routes {
            let routes = model.browsingRoutes
            if routes.isEmpty { emptyResult }
            ForEach(routes) { result in
                if model.query.isEmpty, routes.first?.id == result.id {
                    Text(model.recentRouteIDs.isEmpty ? AppText.text("公車／捷運路線") : AppText.text("最近查看")).liveFont(.caption, weight: .semibold).foregroundStyle(.secondary).padding(.top, 8)
                } else if model.query.isEmpty, let first = routes.first(where: { !model.recentRouteIDs.contains($0.id) }), first.id == result.id {
                    Text(AppText.text("其他路線")).liveFont(.caption, weight: .semibold).foregroundStyle(.secondary).padding(.top, 12)
                }
                let route = result.route
                Button { model.selectRoute(route, variantOnly: result.matchedVariant != nil) } label: {
                    HStack(spacing: 12) {
                        RouteBadge(name: route.localizedName, tintName: route.name)
                        VStack(alignment: .leading, spacing: 4) {
                            if result.matchedVariant != nil {
                                Text(result.localizedName).liveFont(.subheadline, weight: .semibold).lineLimit(2)
                            }
                            Text(route.localizedDestination(direction: "1") + " → " + route.localizedDestination(direction: "0")).liveFont(.subheadline).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").liveFont(.caption).foregroundStyle(.tertiary)
                    }.padding(.vertical, 12 * CGFloat(live.appearance.spacingScale)).contentShape(Rectangle())
                }.buttonStyle(RowPressStyle()).accessibilityIdentifier("route-result-" + route.id)
                Divider()
            }
        }
    }

    @ViewBuilder private var emptyResult: some View {
        if model.mode == .stops, model.query.isEmpty {
            EmptyStateView(symbol: "mappin.slash", title: live.text("這附近沒有站牌"), message: live.text("移動地圖看看其他區域。"))
                .accessibilityElement(children: .combine).accessibilityIdentifier("browse-empty-nearby")
        } else {
            EmptyStateView(symbol: "magnifyingglass", title: model.query.isEmpty ? live.text("沒有符合的結果") : AppText.text("找不到「%@」", model.query),
                           message: live.text(model.mode == .stops ? "試試站名、地址或英文站名。" : "試試路線號碼、起訖站或支線名稱。"))
                .accessibilityElement(children: .combine).accessibilityIdentifier("browse-empty-results")
        }
    }
}

private struct RouteSearchKeypad: View {
    @Environment(\.liveSettings) private var live
    @Binding var query: String
    let useKeyboard: () -> Void
    private let keys = [["紅", "藍", "1", "2", "3"], ["棕", "綠", "4", "5", "6"],
                        ["橘", "小", "7", "8", "9"], ["通勤", "幹線", "F", "0", "⌫"]]
    private func color(_ key: String) -> Color {
        switch key { case "紅": return .red; case "藍": return .blue; case "棕": return .brown
        case "綠": return .green; case "橘": return .orange; default: return .primary }
    }
    private func enter(_ key: String) {
        if key == "⌫" { if !query.isEmpty { query.removeLast() } }
        else if ["紅", "藍", "棕", "綠", "橘", "小"].contains(key) {
            query = AppText.text(key) + query.filter(\.isNumber)
        } else if key.count > 1 { query = AppText.text(key) }
        else { query += key }
        Haptics.selection()
    }
    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(["A", "L", "E", "黃", "快", "內科", "市民", "南軟", "貓空", "懷恩", "區", "副"], id: \.self) { key in
                            Button { enter(key) } label: {
                                Text(AppText.text(key)).padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                            }
                        }
                    }
                }
                Button(action: useKeyboard) { Image(systemName: "keyboard").frame(width: 44, height: 44).contentShape(Rectangle()) }
                    .accessibilityLabel(AppText.text("一般文字鍵盤")).accessibilityIdentifier("route-text-keyboard")
            }.liveFont(.subheadline, weight: .medium)
            ForEach(keys, id: \.self) { row in
                HStack(spacing: 7) {
                    ForEach(row, id: \.self) { key in
                        Button { enter(key) } label: {
                            Group {
                                if key == "⌫" { Image(systemName: "delete.left") }
                                else { Text(AppText.text(key)).lineLimit(1).minimumScaleFactor(0.6) }
                            }.liveFont(.title3, weight: .medium).frame(maxWidth: .infinity, minHeight: 48)
                                .foregroundStyle(color(key)).background(color(key).opacity(0.075), in: live.shape(.badge))
                                .contentShape(Rectangle())
                        }.buttonStyle(PhonePressStyle()).accessibilityIdentifier("route-key-" + key)
                            .accessibilityLabel(key == "⌫" ? AppText.text("刪除一字") : AppText.text(key))
                    }
                }
            }
        }.padding(.horizontal, 14).padding(.top, 6).padding(.bottom, 8).background(.regularMaterial)
    }
}

private struct StationDetails: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    let station: Station
    @State private var showTimingInfo = false

    /// A vehicle at the platform stands out from the ones still minutes away.
    private func waitColor(_ row: StationArrival, label: String) -> Color {
        if [AppText.text("進站中"), AppText.text("即將進站")].contains(label) { return MapChrome.positive }
        if let seconds = row.nextSeconds, seconds < Int(WaitClock.threshold) { return seconds <= 60 ? MapChrome.positive : Color.primary }
        return .secondary
    }
    /// Two metro services of one line toward the same terminus (頂埔 and 亞東醫院 trains both
    /// run to 南港展覽館) showed as two identical rows; the rider sees one direction.
    private func distinctDirections(_ rows: [StationArrival]) -> [StationArrival] {
        var seen = Set<String>()
        return rows.filter { row in
            guard row.stop.mode != .bus, let route = row.route else { return true }
            return seen.insert(route.lineCode + "|" + route.localizedDestination(direction: row.stop.direction)).inserted
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { timeline in
            let rows = distinctDirections(StationArrival.rows(station: station, metadata: model.metadata, snapshot: model.snapshot, now: timeline.date))
            // Beside live arrivals, the rest are still the timetable's and say 「約」.
            let planned = rows.contains { $0.scheduled != nil }, timetabled = planned && rows.allSatisfy { $0.scheduled != nil }
            VStack(alignment: .leading, spacing: 0) {
                // One slim row: the arrivals below are what the stop was opened for.
                (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))) {
                    Button { model.startStationWalk(station) } label: {
                        Label(live.text("走到這裡"), systemImage: "figure.walk")
                            .lineLimit(1).minimumScaleFactor(0.75).padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(MapActionStyle())
                    .accessibilityLabel(live.text("步行到這個站牌")).accessibilityIdentifier("station-start-walk")
                    ForEach(model.oppositeStations(to: station)) { opposite in
                        Button { model.selectStation(opposite) } label: {
                            Label(AppText.text("改看%@", opposite.localizedBearing), systemImage: "arrow.left.arrow.right")
                                .lineLimit(1).minimumScaleFactor(0.75).padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(MapActionStyle(tint: Color.primary))
                        .accessibilityLabel(AppText.text("改看%@站牌", opposite.localizedBearing))
                        .accessibilityIdentifier("station-opposite-" + opposite.id)
                    }
                }.liveFont(.subheadline, weight: .semibold).padding(.bottom, 14 * CGFloat(live.appearance.spacingScale))
                if station.mode.isTrain { RailStationBoard(model: model, station: station) } else {
                HStack {
                    Label { Text(timetabled ? AppText.text("依時刻表") : station.mode == .bus ? live.text("官方到站預估") : live.text("列車方向")) } icon: {
                        Image(systemName: timetabled ? "calendar" : station.mode == .bus ? "clock.fill" : "tram.fill").foregroundStyle(MapChrome.secondaryText)
                    }.liveFont(.subheadline, weight: .semibold)
                    Spacer()
                    // What the times mean is one tap away instead of a paragraph under every stop.
                    Button { showTimingInfo = true } label: {
                        Image(systemName: "info.circle").liveFont(.subheadline).frame(width: 44, height: 44, alignment: .trailing).contentShape(Rectangle())
                    }.foregroundStyle(.secondary).accessibilityLabel(live.text("到站時間說明")).accessibilityIdentifier("station-time-info")
                        .popover(isPresented: $showTimingInfo) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(timetabled ? AppText.text("這裡目前沒有即時資料。時間由公告的發車時刻加上開到這一站的估計時間，可能早到或晚到。") :
                                        station.mode == .bus ? live.text("到站時間是這條路線的下一班，不代表特定車輛。") : AppText.text("依官方班距估計"))
                                if planned, !timetabled { Text(AppText.text("寫「約」或「每幾分一班」的是時刻表推估，其他是官方即時預估。")) }
                                if station.mode != .bus {
                                    ForEach(rows) { row in
                                        if let window = model.metadata.metro.boardingWindow(routeID: row.stop.serviceID, direction: row.stop.direction, stationID: row.stop.stationID) {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(row.route?.towardLabel(direction: row.stop.direction) ?? "").fontWeight(.semibold)
                                                Text(AppText.text("首班 %@ · 末班 %@", window.firstClock, window.lastClock)).foregroundStyle(.secondary).monospacedDigit()
                                            }
                                        }
                                    }
                                }
                                if !timetabled, let time = station.mode == .bus ? model.busArrivals.updatedAt : model.snapshot.estimates.updatedAt {
                                    Text(AppText.text("取得時間：%@", time.formatted(SourceStatusView.clockStyle))).foregroundStyle(.secondary).monospacedDigit()
                                }
                            }.liveFont(.subheadline).fixedSize(horizontal: false, vertical: true).padding(20).frame(maxWidth: 300).presentationCompactAdaptation(.popover)
                        }
                }
                if rows.isEmpty { Text(live.text("此站暫無路線資訊")).foregroundStyle(.secondary).padding(.vertical) }
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Button {
                            if let route = row.route { model.selectRoute(route, direction: row.stop.direction, boardingStopID: row.stop.id) }
                        } label: {
                            HStack(spacing: 12) {
                                RouteBadge(name: row.route.map { $0.mode == .bus ? $0.localizedName : $0.lineCode } ?? row.stop.routeID, tintName: row.route?.name ?? row.stop.routeID)
                                Text(row.route?.towardLabel(direction: row.stop.direction) ?? AppText.text("往 %@", AppText.text("方向未提供")))
                                    .liveFont(.body).lineLimit(2)
                                Spacer(minLength: 4)
                                let wait = row.stop.mode == .bus || row.estimateSeconds != nil ? row.busLabel :
                                    model.metroStationWaitLabel(serviceID: row.stop.serviceID, direction: row.stop.direction, stationID: row.stop.stationID, at: timeline.date)
                                Text(wait)
                                    .liveFont(.body, weight: .semibold).monospacedDigit().liveNumericText(wait, countsDown: true)
                                    .foregroundStyle(waitColor(row, label: wait))
                                Image(systemName: "chevron.right").liveFont(.caption, weight: .semibold).foregroundStyle(.tertiary)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(RowPressStyle()).accessibilityIdentifier("station-route-" + row.stop.routeID)
                        // The first and last trains matter when one of them is near; by day they are behind ⓘ.
                        if row.stop.mode != .bus, let window = model.metadata.metro.boardingWindow(routeID: row.stop.serviceID, direction: row.stop.direction, stationID: row.stop.stationID),
                           window.nearsEdge(at: timeline.date) {
                            Text(AppText.text("首班 %@ · 末班 %@", window.firstClock, window.lastClock))
                                .liveFont(.footnote).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }.padding(.vertical, 8 * CGFloat(live.appearance.spacingScale))
                    Divider()
                }
                }
                if station.mode != .bus {
                    let exits = model.metadata.exits(stationID: station.id)
                    if !exits.isEmpty {
                        Label { Text(AppText.text("車站出口")) } icon: { Image(systemName: "door.left.hand.open").foregroundStyle(MapChrome.secondaryText) }
                            .liveFont(.subheadline, weight: .semibold).padding(.top, 20 * CGFloat(live.appearance.spacingScale)).padding(.bottom, 4)
                    }
                    // The signs themselves, in the order of their numbers, instead of a row of text for each.
                    ChipFlow(spacing: 12) {
                        ForEach(exits.sorted { ($0.number ?? "").localizedStandardCompare($1.number ?? "") == .orderedAscending }) { exit in
                            HStack(spacing: 4) {
                                ExitSign(number: exit.number)
                                if exit.accessible { Image(systemName: "figure.roll").liveFont(.subheadline, weight: .semibold).foregroundStyle(.secondary) }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel((AppLanguage.current == .english ? exit.englishName : exit.name)
                                + (exit.accessible ? " · " + AppText.text("無障礙出口") : ""))
                        }
                    }.padding(.vertical, 6)
                }
            }
        }
    }
}

/// When the buses of a route known by its timetable leave the first stop today: the next few, and the whole day on request.
private struct DepartureTimes: View {
    @Environment(\.liveSettings) private var live
    let route: BusRoute
    let direction: String
    let date: Date
    @State private var wholeDay = false

    var body: some View {
        if let service = route.servicePlans[direction]?.service(at: date) {
            let now = Int(BusServiceWindow.secondsOfDay(at: date) / 60), next = service.departures.filter { $0 >= now }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Label { Text(AppText.text("起站發車")) } icon: { Image(systemName: "calendar").foregroundStyle(MapChrome.secondaryText) }
                        .liveFont(.subheadline, weight: .semibold)
                    Spacer(minLength: 8)
                    if service.departures.count > 6 {
                        Button { withAnimation(InterfaceMotion.content) { wholeDay.toggle() } } label: {
                            HStack(spacing: 4) {
                                Text(AppText.text("全天 %@ 班", service.departures.count))
                                Image(systemName: "chevron.down").liveFont(.caption2, weight: .semibold).rotationEffect(.degrees(wholeDay ? 180 : 0))
                            }.liveFont(.subheadline).foregroundStyle(.secondary).frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(PhonePressStyle()).accessibilityIdentifier("route-departures-all")
                    }
                }
                if service.rests { Text(AppText.text("今日未營運")).foregroundStyle(.secondary) }
                else if service.departures.isEmpty {
                    if let headway = service.headway {
                        let lower = Int((headway.lowerSeconds / 60).rounded()), upper = Int((headway.upperSeconds / 60).rounded())
                        Text(lower == upper ? AppText.text("每 %@ 分一班", upper) : AppText.text("每 %@–%@ 分一班", lower, upper))
                    }
                    if let window = service.window {
                        Text(AppText.text("首班 %@ · 末班 %@", clock(window.firstMinute), clock(window.lastMinute))).foregroundStyle(.secondary).monospacedDigit()
                    }
                } else if next.isEmpty, !wholeDay {
                    Text(AppText.text("末班已過")).foregroundStyle(.secondary)
                } else {
                    ChipFlow(spacing: 8) {
                        ForEach(wholeDay ? service.departures : Array(next.prefix(6)), id: \.self) { minute in
                            Text(clock(minute)).monospacedDigit().fontWeight(minute == next.first ? .bold : .regular)
                                .foregroundStyle(minute == next.first ? Color.white : minute < now ? Color.secondary : .primary)
                                .padding(.horizontal, 10).frame(minHeight: 32)
                                .background(minute == next.first ? Color(accentFill: live.appearance.accentColor) : Color(uiColor: .tertiarySystemFill), in: Capsule())
                        }
                    }
                }
            }.liveFont(.subheadline).accessibilityIdentifier("route-departures")
        }
    }
    private func clock(_ minute: Int) -> String { String(format: "%02d:%02d", minute / 60 % 24, minute % 60) }
}

private struct RouteDetails: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let route: BusRoute

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.routeDirections.count > 1 {
                Picker(AppText.text("行駛方向"), selection: $model.direction) {
                    ForEach(model.routeDirections, id: \.self) { direction in
                        Text(route.towardLabel(direction: direction)).tag(direction)
                    }
                }.pickerStyle(.segmented)
            } else {
                Text(route.towardLabel(direction: model.direction)).liveFont(.subheadline).foregroundStyle(.secondary)
            }
            boardingStopSelector
            TimelineView(.periodic(from: .now, by: 15)) { timeline in
                if route.mode != .bus {
                    if let stop = model.routeBoardingStop {
                        let stops = model.metadata.orderedStops(routeID: route.id, direction: model.direction)
                        if let index = stops.firstIndex(where: { $0.id == stop.id }), index < stops.count - 1 {
                            let ride = TransitRide(route: route, direction: model.direction, stops: Array(stops[index...]), coordinates: [])
                            MetroBoardingRows(model: model, ride: ride, date: timeline.date)
                        }
                    }
                } else if model.metadata.isTimetabled(route) {
                    DepartureTimes(route: route, direction: model.direction, date: timeline.date)
                } else {
                let buses = model.routeVehicles()
                if let stop = model.routeBoardingStop {
                    let group = RouteBoardingVehicles(stop: stop, vehicles: buses, metadata: model.metadata, at: timeline.date)
                    if group.approaching.isEmpty {
                        Text(AppText.text("往此站的車輛位置待確認")).liveFont(.subheadline).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Label { Text(AppText.text("往此站的公車")) } icon: { Image(systemName: "bus.fill").foregroundStyle(MapChrome.secondaryText) }
                            .liveFont(.subheadline, weight: .semibold).frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(Array(group.approaching.prefix(3).enumerated()), id: \.element.id) { index, approach in
                            boardingVehicle(approach, stop: stop, nearest: index == 0, at: timeline.date)
                        }
                        if group.approaching.count > 3 {
                            DisclosureGroup(AppText.text("後續 %@ 輛", group.approaching.count - 3)) {
                                ForEach(Array(group.approaching.dropFirst(3))) { boardingVehicle($0, stop: stop, nearest: false, at: timeline.date) }
                            }.liveFont(.subheadline)
                        }
                    }
                    if !group.other.isEmpty {
                        DisclosureGroup(AppText.text("其他公車 · %@", group.other.count)) {
                            ForEach(group.other) { entry in
                                HStack {
                                    Button { model.selectVehicle(entry.vehicle) } label: {
                                        HStack {
                                            Text(entry.vehicle.plate).monospaced().liveFont(.subheadline, weight: .medium)
                                            Spacer()
                                            Text(otherReason(entry.reason)).liveFont(.caption).foregroundStyle(.secondary)
                                            Image(systemName: "chevron.right").liveFont(.caption)
                                        }.frame(minHeight: 44).contentShape(Rectangle())
                                    }.buttonStyle(RowPressStyle())
                                }
                            }
                        }.liveFont(.subheadline).accessibilityIdentifier("route-other-vehicles")
                    }
                } else if buses.isEmpty {
                    Text(AppText.text("此方向暫無車輛回報")).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText)
                } else {
                    DisclosureGroup {
                        ForEach(buses) { bus in VehicleRow(vehicle: bus) { model.selectVehicle(bus) } }
                    } label: { Text(AppText.text("沿線公車 · %@", buses.count)).foregroundStyle(Color.primary) }.liveFont(.subheadline)
                }
                }
            }
            TimelineView(.periodic(from: .now, by: 15)) { timeline in
                let shared = sharedStatus(at: timeline.date)
                VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label { Text(route.mode != .bus ? AppText.text("沿線車站") : AppText.text("沿線站牌")) } icon: {
                        Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").foregroundStyle(MapChrome.secondaryText)
                    }.liveFont(.headline)
                    if let shared { Text(shared).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).accessibilityIdentifier("route-shared-status") }
                    Spacer(minLength: 4)
                    // Beside the stops it changes, instead of ahead of everything else on the page.
                    if model.routeVariants.count > 1 { variantMenu }
                }.padding(.top, 8 * CGFloat(live.appearance.spacingScale))
                let stops = model.routeStops, buses = approachedStops(stops, at: timeline.date), tint = RouteTint.accent(for: route.name)
                VStack(spacing: 0) {
                ForEach(Array(stops.enumerated()), id: \.element.id) { index, stop in
                    let chosen = model.routeBoardingStopID == stop.id, wait = stopLabel(stop, at: timeline.date), bus = buses.contains(stop.id)
                    Button {
                        model.chooseRouteBoardingStop(stop)
                    } label: {
                        HStack(spacing: 8) {
                            BilingualName(stop).liveFont(.subheadline, weight: chosen ? .bold : .medium)
                            Spacer(minLength: 8)
                            if shared == nil { Text(wait).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).monospacedDigit() }
                        }.padding(.leading, TripRail.width + 10).padding(.vertical, 6).frame(maxWidth: .infinity, minHeight: 46)
                            .background(alignment: .leading) {
                                StopRail(tint: tint, first: index == 0, last: index == stops.count - 1, marked: chosen, bus: bus)
                            }.contentShape(Rectangle())
                    }.buttonStyle(RowPressStyle()).accessibilityIdentifier("route-boarding-stop-" + stop.id)
                        .accessibilityValue(([chosen ? AppText.text("上車站") : nil, bus ? AppText.text("有公車正開往這站") : nil] as [String?]).compactMap { $0 }.joined(separator: ", "))
                }
                }
                }
            }
        }
    }
    /// The stops a bus is on its way to right now.
    private func approachedStops(_ stops: [BusStop], at date: Date) -> Set<String> {
        guard route.mode == .bus, !model.metadata.isTimetabled(route) else { return [] }
        let shown = Set(stops.map(\.id))
        return Set(model.routeVehicles().compactMap { bus in
            model.metadata.journey(routeID: bus.routeID, direction: bus.direction)?.upcoming(vehicle: bus, at: date).first { shown.contains($0.stop.id) }?.stop.id
        })
    }
    private func stopLabel(_ stop: BusStop, at date: Date) -> String {
        guard route.mode == .bus else { return model.metadata.metro.station(stop.stationID)?.code ?? "" }
        return model.metadata.scheduledArrival(stop, at: date, unless: model.snapshot.estimates)?.label ?? EstimateFeed.label(model.snapshot.estimates.value(routeID: route.parentID, stopID: stop.id, at: date), at: date)
    }
    /// 「尚未發車」 on every stop of a route at night says one thing forty times: it is said once, beside the heading.
    private func sharedStatus(at date: Date) -> String? {
        guard route.mode == .bus, model.routeStops.count > 1 else { return nil }
        var label: String?
        for stop in model.routeStops {
            if let scheduled = model.metadata.scheduledArrival(stop, at: date, unless: model.snapshot.estimates) { guard scheduled.seconds == nil, scheduled.kind != .opens else { return nil } }
            else if let seconds = model.snapshot.estimates.value(routeID: route.parentID, stopID: stop.id, at: date), seconds >= 0 { return nil }
            let mine = stopLabel(stop, at: date)
            if let label, label != mine { return nil }
            label = mine
        }
        return label
    }
    private var variantMenu: some View {
        Menu {
            Button { model.changeRouteVariant(nil) } label: {
                Label(live.text("全部支線"), systemImage: model.allRouteVariants ? "checkmark" : "point.topleft.down.to.point.bottomright.curvepath")
            }
            ForEach(model.routeVariants) { variant in
                Button { model.changeRouteVariant(variant) } label: {
                    if !model.allRouteVariants && variant.id == route.id {
                        Label(variant.localizedDisplayName, systemImage: "checkmark")
                    } else { Text(variant.localizedDisplayName) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(model.allRouteVariants ? AppText.text("全部支線 · %@", model.routeVariants.count) : route.localizedDisplayName).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").liveFont(.caption2, weight: .semibold)
            }.liveFont(.subheadline, weight: .medium).padding(.horizontal, 12).frame(minHeight: 34)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule()).frame(minHeight: 44).contentShape(Rectangle())
        }.accessibilityLabel(live.text("選擇支線")).accessibilityIdentifier("route-variant-menu")
    }
    /// Where the rider gets on and when the next one comes, as one card.
    private var boardingStopSelector: some View {
        VStack(spacing: 0) {
            Menu {
                ForEach(model.routeStops) { stop in
                    Button { model.chooseRouteBoardingStop(stop) } label: {
                        if model.routeBoardingStopID == stop.id { Label(stop.bilingualName, systemImage: "checkmark") }
                        else { Text(stop.bilingualName) }
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "mappin.circle.fill").liveFont(.title3).foregroundStyle(MapChrome.secondaryText)
                    if let stop = model.routeBoardingStop {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AppText.text("上車站") + (model.location.usableCoordinate.map { " · " + distanceLabel($0.distance(to: stop.coordinate)) } ?? ""))
                                .liveFont(.caption).foregroundStyle(.secondary)
                            BilingualName(stop).liveFont(.subheadline, weight: .semibold).lineLimit(2)
                        }
                    } else { Text(AppText.text("選擇上車站")).liveFont(.subheadline, weight: .semibold) }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.up.chevron.down").liveFont(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 52).contentShape(Rectangle())
            }.foregroundStyle(.primary).accessibilityIdentifier("route-boarding-selector")
            if route.mode == .bus, let stop = model.routeBoardingStop {
                Divider()
                TimelineView(.periodic(from: .now, by: 1)) { clock in
                    let scheduled = model.metadata.scheduledArrival(stop, at: clock.date, unless: model.snapshot.estimates)
                    let seconds = scheduled == nil ? model.snapshot.estimates.value(routeID: route.parentID, stopID: stop.id, at: clock.date) : scheduled?.seconds.map { Int($0) }
                    let next = scheduled?.label ?? EstimateFeed.label(seconds)
                    HStack(alignment: .firstTextBaseline) {
                        Text(scheduled == nil ? AppText.text("官方下一班") : AppText.text("依時刻表")).liveFont(.subheadline).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Text(next).liveFont(.title2, weight: .bold).monospacedDigit().liveNumericText(next, countsDown: true)
                            .foregroundStyle(seconds.map { (0...60).contains($0) } == true ? MapChrome.positive : Color.primary)
                    }.frame(minHeight: 48).accessibilityElement(children: .combine).accessibilityIdentifier("route-stop-official-arrival")
                }
            }
        }.padding(.horizontal, 14 * CGFloat(live.appearance.spacingScale))
            .background(Color(uiColor: .tertiarySystemFill), in: live.shape(.row))
    }
    private func boardingVehicle(_ approach: VehicleApproach, stop: BusStop, nearest: Bool, at date: Date) -> some View {
        let display = model.arrivalDisplay(approach.vehicle, stopID: stop.id, at: date)
        return Button { model.selectVehicle(approach.vehicle) } label: {
            HStack(spacing: 12) {
                Image(systemName: nearest ? "bus.fill" : "bus").foregroundStyle(nearest ? Color.primary : MapChrome.secondaryText)
                Text(approach.vehicle.plate).liveFont(.body, weight: .medium).monospaced()
                Spacer(minLength: 4)
                let arrival = display.prediction != nil ? display.label : AppText.text("時間待確認")
                Text(arrival).liveFont(.subheadline, weight: .medium).monospacedDigit().liveNumericText(arrival, countsDown: true)
                Image(systemName: "scope").foregroundStyle(MapChrome.secondaryText).accessibilityLabel(AppText.text("追蹤"))
            }.frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(RowPressStyle()).accessibilityIdentifier("route-approaching-" + approach.vehicle.plate)
    }
    private func otherReason(_ reason: RouteBoardingVehicles.OtherReason) -> String {
        switch reason {
        case .passed: return AppText.text("已過此站")
        case .differentPattern: return AppText.text("不經此站")
        case .positionUnknown: return AppText.text("位置待確認")
        case .notRunning: return AppText.text("尚未行駛")
        }
    }
}

private struct VehicleDetails: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let vehicle: BusVehicle

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if vehicle.destination != "方向未提供" { Text(AppText.text("往 %@", vehicle.localizedDestination)).liveFont(.headline) }
            if !model.planner.started, let next = model.upcomingStops.first {
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(live.text("官方下一班")).liveFont(.caption).foregroundStyle(.secondary)
                            BilingualName(next.stop).liveFont(.subheadline, weight: .semibold).lineLimit(2)
                        }
                        Spacer(minLength: 4)
                        let arrival = EstimateFeed.label(model.snapshot.estimates.value(routeID: vehicle.parentRouteID, stopID: next.stop.id, at: timeline.date))
                        Text(arrival)
                            .liveFont(.title, weight: .semibold).monospacedDigit().lineLimit(2).minimumScaleFactor(0.75)
                            .liveNumericText(arrival, countsDown: true)
                            .accessibilityIdentifier("browse-hero-official-arrival")
                    }
                }
            }
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                // Late, jumping or not yet matched to the road: the line says so instead of the usual status.
                let issue = vehicle.trackingLabel(at: timeline.date)
                let fresh = issue == nil
                let speed = fresh && vehicle.hasSpeed ? " · " + vehicle.speedLabel : ""
                let age = max(0, Int(timeline.date.timeIntervalSince(vehicle.observedAt)))
                let status = (issue ?? vehicle.statusLabel) + speed
                Label {
                    // How old the position is matters once it is no longer live.
                    Text(fresh ? status : status + " · " + AppText.text("%@ 秒前", age)).monospacedDigit().liveNumericText(status)
                } icon: {
                    Image(systemName: fresh ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle.fill").foregroundStyle(fresh ? Color.green : MapChrome.caution)
                        .symbolSwap(fresh)
                }.liveFont(.subheadline, weight: .semibold).foregroundStyle(fresh ? Color.primary : MapChrome.caution)
            }
            HStack(spacing: 10) {
                // One button follows and stops following, as the follow circle on the map does.
                Button {
                    if model.following { model.following = false }
                    else { model.following = model.beginFollowing(vehicle.id); model.focusMap(.vehicle(vehicle.id)) }
                    Haptics.toggle(model.following)
                } label: {
                    Label(model.following ? AppText.text("追蹤中") : live.text("跟隨公車"), systemImage: "scope")
                        .frame(maxWidth: .infinity, minHeight: 48).smoothChanges(model.following)
                }
                    .buttonStyle(MapActionStyle(prominent: !model.following))
                    .accessibilityHint(model.following ? AppText.text("停止跟車") : "")
                Button {
                    if let route = model.metadata.route(vehicle.routeID) { model.selectRoute(route, direction: vehicle.direction, variantOnly: true) }
                } label: { Text(live.text("查看路線")).frame(maxWidth: .infinity, minHeight: 48) }.buttonStyle(MapActionStyle())
            }.liveFont(.subheadline, weight: .semibold)
            let upcoming = model.upcomingStops
            // The first stop already leads the page while no trip is under way.
            let later = model.planner.started ? Array(upcoming.prefix(3)) : Array(upcoming.dropFirst().prefix(3))
            if !later.isEmpty {
                Divider()
                Label { Text(live.text("官方到站預估")) } icon: { Image(systemName: "clock.fill").foregroundStyle(MapChrome.secondaryText) }
                    .liveFont(.subheadline, weight: .semibold)
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                VStack(spacing: 0) {
                ForEach(later, id: \.stop.id) { progress in
                    Button {
                        if let station = model.metadata.stations[progress.stop.stationID] { model.selectStation(station) }
                    } label: {
                        HStack {
                            BilingualName(progress.stop).lineLimit(2)
                            Spacer(minLength: 8)
                            let arrival = EstimateFeed.label(model.snapshot.estimates.value(routeID: vehicle.parentRouteID, stopID: progress.stop.id, at: timeline.date))
                            Text(arrival)
                                .foregroundStyle(.secondary).monospacedDigit().liveNumericText(arrival, countsDown: true).accessibilityIdentifier("browse-official-arrival-" + progress.stop.id)
                        }.liveFont(.subheadline).padding(.leading, TripRail.width + 10).padding(.vertical, 6).frame(minHeight: 46)
                            .background(alignment: .leading) { StopRail(tint: RouteTint.accent(for: vehicle.routeName)) }.contentShape(Rectangle())
                    }.buttonStyle(RowPressStyle())
                }
                }
                }
            }
            let stops = model.metadata.orderedStops(routeID: vehicle.routeID, direction: vehicle.direction)
                .sorted { $0.coordinate.distance(to: vehicle.rawCoordinate) < $1.coordinate.distance(to: vehicle.rawCoordinate) }
            if upcoming.isEmpty, let stop = stops.first {
                Divider()
                Text(AppText.text("最後 GPS 附近 · %@", stop.localizedName)).liveFont(.subheadline, weight: .semibold)
                Text(AppText.text("GPS 直線距離 %@", distanceLabel(vehicle.rawCoordinate.distance(to: stop.coordinate))))
                    .liveFont(.caption).foregroundStyle(.secondary)
                Button {
                    if let station = model.metadata.stations[stop.stationID] { model.selectStation(station) }
                } label: { Label(live.text("查看此站到站預估"), systemImage: "mappin.and.ellipse").frame(minHeight: 44) }
                    .secondaryAction()
            }
            // How the bus is drawn and what kind it is: after what the page was opened for.
            Divider()
            if vehicle.localizedProvider != nil || vehicle.lowFloor {
                HStack(spacing: 14) {
                    if let provider = vehicle.localizedProvider { Label(provider, systemImage: "building.2") }
                    if vehicle.lowFloor { Label(live.text("低底盤"), systemImage: "figure.roll") }
                }.liveFont(.subheadline).foregroundStyle(.secondary)
            }
            Toggle(AppText.text("淡化建築、凸顯這輛車"), isOn: $model.highlightVehicle).accentSwitch().liveFont(.subheadline)
        }
    }
}

struct VehicleRow: View {
    @Environment(\.liveSettings) private var live
    let vehicle: BusVehicle
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "bus.fill").foregroundStyle(.secondary).liveFont(.title3).frame(width: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(vehicle.plate).liveFont(.body, weight: .semibold).monospaced()
                    Text(vehicle.destination == "方向未提供" ? vehicle.localizedRouteName : AppText.text("%@ · 往 %@", vehicle.localizedRouteName, vehicle.localizedDestination)).liveFont(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 6)
                TimelineView(.periodic(from: .now, by: 15)) { timeline in
                    let reliable = vehicle.hasReliablePosition(at: timeline.date)
                    Group {
                        Text(reliable ? vehicle.speedLabel : vehicle.trackingIssue == .missing ? AppText.text("訊號暫缺") : vehicle.trackingIssue == .rejected ? AppText.text("確認中") : AppText.text("延遲"))
                            .foregroundStyle(reliable ? Color.secondary : MapChrome.caution)
                    }.liveFont(.subheadline).monospacedDigit()
                }
                Image(systemName: "chevron.right").liveFont(.caption).foregroundStyle(.tertiary)
            }.padding(.vertical, 14 * CGFloat(live.appearance.spacingScale)).contentShape(Rectangle())
        }.buttonStyle(RowPressStyle())
    }
}

/// A route sign: white text on the route family's colour, as on Taipei bus
/// signs and Apple Maps transit badges.
struct RouteBadge: View {
    @Environment(\.liveSettings) private var live
    let name: String
    /// The official Chinese name decides the colour when `name` is translated.
    var tintName: String? = nil
    var compact = false
    var body: some View {
        Text(name).liveFont(compact ? .subheadline : .headline, weight: .bold).lineLimit(compact ? 1 : 2).minimumScaleFactor(compact ? 0.75 : 0.9)
            .monospacedDigit()
            .padding(.horizontal, (compact ? 7 : 10) * CGFloat(live.appearance.spacingScale))
            .padding(.vertical, (compact ? 3 : 6) * CGFloat(live.appearance.spacingScale)).frame(minWidth: compact ? 34 : 52)
            // A name no wider than four Chinese characters never breaks in two ("240／直", "500延區／3").
            .fixedSize(horizontal: name.count <= 4 || name.reduce(0) { $0 + ($1.isASCII ? 1 : 2) } <= 8, vertical: false)
            .foregroundStyle(RouteTint.signInk(for: tintName ?? name))
            .background(RouteTint.color(for: tintName ?? name), in: live.shape(compact ? .badgeCompact : .badge))
    }
}

private struct AppInformationView: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    @ObservedObject private var diagnostics = JourneyDiagnostics.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            // Short and grouped like iOS Settings: what people change is on top; sources, licences
            // and every privacy explanation sit one level deeper.
            List {
                Section { brandHeader }
                Section {
                    NavigationLink { ProSettingsView(model:model) } label: {
                        SettingsLabel(title: AppText.text("一路 Pro"), symbol: "star.fill", color: Brand.accent)
                    }.accessibilityIdentifier("settings-pro")
                }
                // Only problems surface here; the full data notes live under 資料來源.
                if model.snapshot.vehicleError != nil || model.snapshot.estimates.error != nil || model.metadataNotice != nil {
                    Section {
                        if let error = model.snapshot.vehicleError {
                            Label { Text(live.text(error)) } icon: { Image(systemName: "wifi.exclamationmark").foregroundStyle(.red) }
                        }
                        if let error = model.snapshot.estimates.error {
                            Label { Text(live.text(error)) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow) }
                        }
                        if let notice = model.metadataNotice {
                            Label { Text(live.text(notice)) } icon: { Image(systemName: "info.circle.fill").foregroundStyle(.blue) }
                        }
                    }
                }
                Section {
                    Toggle(isOn: Binding(get: { model.language == .english }, set: { model.setLanguage($0 ? .english : .traditionalChinese) })) {
                        SettingsLabel(title: "English", symbol: "globe", color: .blue)
                    }.accentSwitch().accessibilityIdentifier("app-language-toggle")
                    if AssistantServer.configured {
                        NavigationLink { AssistantSettingsView() } label: {
                            SettingsLabel(title: AppText.text("語音與 AI"), symbol: "waveform", color: .purple)
                        }.accessibilityIdentifier("settings-assistant")
                    }
                    NavigationLink { MapSettingsView(model: model) } label: {
                        SettingsLabel(title: AppText.text("地圖"), symbol: "map.fill", color: .green)
                    }.accessibilityIdentifier("settings-map")
                    NavigationLink { FareSettingsView(model: model) } label: {
                        SettingsLabel(title: AppText.text("車資"), symbol: "ticket.fill", color: .orange)
                    }.accessibilityIdentifier("settings-fares")
                    NavigationLink {
                        List { CommuteHabitSettings(habits: model.commuteHabits) }
                            .navigationTitle(AppText.text("通勤提示")).navigationBarTitleDisplayMode(.inline)
                    } label: {
                        SettingsLabel(title: AppText.text("通勤提示"), symbol: "clock.arrow.2.circlepath", color: .teal)
                    }.accessibilityIdentifier("settings-commute")
                }
                Section {
                    NavigationLink { OfficialNoticesView() } label: {
                        SettingsLabel(title: AppText.text("交通公告"), symbol: "megaphone.fill", color: .red)
                    }.accessibilityIdentifier("official-service-notices")
                }
                Section {
                    NavigationLink { DataSourcesView(model: model) } label: {
                        SettingsLabel(title: AppText.text("資料來源"), symbol: "server.rack", color: .gray)
                    }.accessibilityIdentifier("settings-sources")
                    NavigationLink { PrivacyExplanationView() } label: {
                        SettingsLabel(title: AppText.text("隱私"), symbol: "hand.raised.fill", color: .blue)
                    }.accessibilityIdentifier("settings-privacy")
                    Link(destination: URL(string: "https://rio10255254.github.io/TaipeiBus/privacy.html")!) {
                        SettingsLabel(title: AppText.text("完整隱私政策"), symbol: "doc.text.fill", color: .gray)
                    }.accessibilityIdentifier("app-privacy-policy")
                    Link(destination: URL(string: "https://rio10255254.github.io/TaipeiBus/support.html")!) {
                        SettingsLabel(title: AppText.text("支援與聯絡"), symbol: "questionmark", color: .indigo)
                    }.accessibilityIdentifier("app-support")
                    ShareLink(item:diagnostics.report) {
                        SettingsLabel(title: AppText.text("分享路線規劃紀錄"), symbol: "square.and.arrow.up", color: .cyan)
                    }.accessibilityIdentifier("share-journey-diagnostics")
                } header: { Text(AppText.text("關於")) }
            }
            .smoothChanges(model.language)
            .navigationTitle(AppText.text("資訊與設定")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button { dismiss() } label: { BarGlyph(symbol: "xmark") }.accessibilityLabel(live.text("完成")) } }
        }
    }

    /// The app's own card at the top, as an app's page opens in iOS Settings.
    private var brandHeader: some View {
        HStack(spacing: 14) {
            Image("BrandMark").resizable().scaledToFit().frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 13.5, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 13.5, style: .continuous).strokeBorder(Color.primary.opacity(0.08)) }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(AppText.text("一路")).font(.title2.bold())
                    if model.language != .english { Text("OneRoad").font(.subheadline.weight(.semibold)).foregroundStyle(MapChrome.secondaryText) }
                }
                Text(AppText.text("公車、捷運、火車、YouBike 與計程車，一路接到底。")).font(.footnote).foregroundStyle(.secondary)
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text(AppText.text("版本 %@", version)).font(.caption).foregroundStyle(.tertiary).monospacedDigit()
                }
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 6).accessibilityElement(children: .combine).accessibilityIdentifier("settings-brand")
    }
}

/// 語音與 AI: online AI and how the conversation listens, answers and sounds, then how it looks.
private struct AssistantSettingsView: View {
    var body: some View {
        List {
            if VoiceConversation.available { VoiceChatSettings() }
            VoiceStyleSettings()
        }
        .navigationTitle(AppText.text("語音與 AI")).navigationBarTitleDisplayMode(.inline)
    }
}

/// 地圖: the switches; credits are under 資料來源.
private struct MapSettingsView: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    var body: some View {
        List {
            Section {
                Toggle(isOn: $model.highlightVehicle) {
                    SettingsLabel(title: AppText.text("選車時淡化建築"), symbol: "building.2.fill", color: .gray)
                }.accentSwitch()
                if live.display.bikeStations {
                    Toggle(isOn: $model.bikeStationsOn) {
                        SettingsLabel(title: AppText.text("顯示 YouBike 站點"), symbol: "bicycle", color: .mint)
                    }.accentSwitch().accessibilityIdentifier("bike-stations-toggle")
                }
            } footer: {
                if live.display.bikeStations { Text(live.text("放大到街道尺度時顯示 YouBike 2.0 站點，點站點可看可借車輛與可還空位。")) }
            }
            Section {
                Toggle(isOn: $model.nightNavigation) {
                    SettingsLabel(title: AppText.text("夜間導航使用深色"), symbol: "moon.fill", color: .indigo)
                }.accentSwitch().accessibilityIdentifier("night-navigation-toggle")
            } footer: {
                Text(live.text("日落後到日出前導航時，畫面與地圖自動改為深色，減少夜間刺眼。"))
            }
        }
        .navigationTitle(AppText.text("地圖")).navigationBarTitleDisplayMode(.inline)
    }
}

/// 車資: the ticket type and TPASS pass each route option's fare is worked out for.
private struct FareSettingsView: View {
    @ObservedObject var model: TransitAppModel
    var body: some View {
        List {
            Section {
                Picker(AppText.text("票種"), selection: $model.fareClass) {
                    ForEach(FareClass.allCases) { choice in Text(choice.title).tag(choice) }
                }.accessibilityIdentifier("fare-class-picker")
            } footer: {
                Text(AppText.text("路線方案依悠遊卡票種計算車資與捷運公車轉乘優惠。捷運沒有學生票，學生搭捷運付全票；捷運孩童票限臺北市、新北市兒童。"))
            }
            Section {
                Toggle(AppText.text("使用 TPASS 月票"), isOn: $model.tpassOn).accentSwitch().accessibilityIdentifier("tpass-toggle")
            } footer: {
                Text(AppText.text("基北北桃 TPASS 涵蓋臺北捷運、新北捷運與輕軌、機場捷運，以及四市的市區公車，這些路段不另計車資。貓空纜車需另外付費。"))
            }
        }
        .navigationTitle(AppText.text("車資")).navigationBarTitleDisplayMode(.inline)
    }
}

/// Where the data comes from, with links and licences.
private struct DataSourcesView: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    var body: some View {
        List {
            Section {
                Text(AppText.text("%@ 條路線 · %@ 個走法", model.metadata.routeCatalog.groups.count, model.metadata.routes.count))
                Text(live.text("臺北市公共運輸處公開資料，含臺北市與新北市公車，每 5 秒檢查定位。個別公車回報時間以車輛資訊為準。"))
                Text(live.text("官方到站預估沒有車牌資訊；請以站牌的路線預估為準。"))
                Text(live.text("回到 App 時立即更新；背景暫停畫面與輪詢。官方車輛資料會持續產生。"))
                Link(AppText.text("公開資料說明"), destination: URL(string: "https://pto.gov.taipei/News_Content.aspx?n=A1DF07A86105B6BB&s=55E8ADD164E4F579&sms=2479B630A6BD8079")!)
                Text(AppText.text("站間車程與車資來自交通部運輸資料流通服務平臺（TDX）；車資依設定的悠遊卡票種計算，已扣捷運與公車 1 小時內轉乘優惠（全票 8 元、學生票 6 元、孩童敬老愛心票 4 元），開啟 TPASS 月票時不計其涵蓋的路段，來源不足時仍標示估計。"))
                Link("TDX", destination: URL(string: "https://tdx.transportdata.tw/")!)
            } header: { SectionHeader(title: AppText.text("公車"), symbol: "bus.fill", color: .blue) }
            Section {
                Text(AppText.text("捷運路線、出口與車程採用官方資料。即時列車資料未啟用時，候車標示為班距估計。"))
                Link(AppText.text("捷運資料說明"),destination:URL(string:"https://www.metro.taipei/cp.aspx?n=BDEB860F2BE3E249")!)
                Text(AppText.text("機場捷運的列車位置與車廂擁擠程度來自桃園捷運公司開放資料，約每分鐘更新，依政府資料開放授權條款使用；連不上時改用公告時刻。"))
                Link(AppText.text("桃園捷運列車即時資訊"), destination: URL(string: "https://data.gov.tw/dataset/179391")!)
            } header: { SectionHeader(title: AppText.text("捷運"), symbol: "tram.fill", color: .red) }
            Section {
                Text(AppText.text("高鐵時刻與票價來自交通部 TDX，台鐵時刻與票價來自臺灣鐵路公司開放資料，每天更新未來四週。顯示的是時刻表時間，台鐵誤點在查得到時另外標示；搭乘前請以車站公告為準。"))
                Text(AppText.text("機場捷運、淡海與安坑輕軌、貓空纜車、高雄捷運、高雄輕軌與臺中捷運的路線、班次與票價來自交通部 TDX；旗津渡輪依高雄市輪船公司公告的航班與票價。"))
                Text(AppText.text("在雙北以外等公車，或搭乘、查看台鐵時，App 會經由自己的伺服器向交通部 TDX 查詢即時到站與誤點。只傳送縣市與站牌名稱，不含位置或身分；查不到時改用時刻表。"))
                Text(AppText.text("雙北以外各縣市公車與公路客運的路線、站牌與班次來自交通部 TDX，內建於 App，沒有車輛位置；沒公布回程時刻的路線以去程班距推估。高雄市公車只公布單日班次，以其間隔估計；沒有公布班次的路線不列入。"))
                Text(AppText.text("雙北以外的公車與客運車資來自 TDX 公布的官方票價；只公布部分站間票價的路線，以確定的最低金額標示「起」。臺中市沒有公布各站票價，以上車時電子票證先扣的全票 15 元標示「起」，市民卡 10 公里免費等優惠未計入。"))
                Link(AppText.text("台鐵開放資料"), destination: URL(string: "https://ods.railway.gov.tw/tra-ods-web/ods")!)
            } header: { SectionHeader(title: AppText.text("火車與其他城市運輸"), symbol: "train.side.front.car", color: .orange) }
            Section {
                Text(AppText.text("YouBike 站點內建於 App，含臺北市、新北市、桃園市、臺中市與高雄市。App 使用期間會預先載入雙北公開的車輛與空位資料，供自行車路線比較，並保留近期報告供再次開啟使用；其他城市在地圖或行程到那裡時才載入。臺北市資料約每分鐘更新，新北市約每 5 分鐘；實際借還以現場為準。"))
                Text(AppText.text("路線規劃會在借車站有車、還車站有空位時才提出 YouBike 方案；沒有即時車位資料就不提出。"))
                Link(AppText.text("YouBike 資料說明"), destination: URL(string: "https://data.taipei/dataset/detail?id=c6bc8aed-557d-41d5-bfb1-8da24f78f2fb")!)
                Link(AppText.text("新北市 YouBike 資料說明"), destination: URL(string: "https://data.ntpc.gov.tw/datasets/010e5b15-3823-4b20-b401-b1cf000550c5")!)
            } header: { SectionHeader(title: "YouBike", symbol: "bicycle", color: .mint) }
            Section {
                Text(AppText.text("計程車車資依各縣市公告的跳表費率估算（2027 年 1 月查核），查不到費率的縣市只顯示時間；縣市範圍來自內政部國土測繪中心。"))
                Link(AppText.text("政府資料開放授權條款"), destination: URL(string: "https://data.gov.tw/license")!)
            } header: { SectionHeader(title: AppText.text("計程車"), symbol: "car.fill", color: .yellow) }
            Section {
                Text(live.text("原生 MapLibre / Metal 地圖，使用 OpenFreeMap 底圖；地形陰影以 AWS Terrain Tiles 預先製作並內建於 App。道路匹配受 GPS 與軌跡精度影響。"))
                Link("OpenFreeMap", destination: URL(string: "https://openfreemap.org")!)
                Link("© OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                Text(AppText.text("地圖先顯示較知名的景點與餐飲，知名程度參考交通部觀光署觀光資訊資料庫（景點、餐飲、旅宿，依政府資料開放授權條款第 1 版使用），以及維基數據與維基百科的閱讀次數（QRank）。語音辨識也用觀光署的地名校正。"))
                Link(AppText.text("政府資料開放授權條款"), destination: URL(string: "https://data.gov.tw/license")!)
                NavigationLink(AppText.text("開源授權")) { LicenseView() }
            } header: { SectionHeader(title: AppText.text("地圖"), symbol: "map.fill", color: .green) }
        }
        .navigationTitle(AppText.text("資料來源")).navigationBarTitleDisplayMode(.inline)
    }
}

private struct PrivacyExplanationView: View {
    @Environment(\.liveSettings) private var live
    var body: some View {
        List {
            Section {
                Text(AppText.text("開啟交通公告時會下載公運處公開新聞稿，不傳送位置或行程；重點摘錄在手機上進行，並保留全文與原文連結。"))
                Text(AppText.text("同意使用線上 AI 理解後，行程那一句話和日期會經由本 App 的伺服器傳給 Anthropic 的 Claude 讀懂，Claude 暫時無法使用時改用 Groq 上的開源模型；伺服器不保存句子，只用每支手機的匿名代號記錄每天次數，兩家服務的金鑰都只存在伺服器、不在 App 裡。未同意或沒有網路時，只在手機上理解。確認後的地點關鍵字與路線起終點仍由 Apple 地圖處理。"))
                Text(AppText.text("按麥克風或對 Siri 說出行程時，聲音只用來轉成文字（支援時在手機上辨識），不儲存錄音。最近說過的句子只存在這支手機，可長按移除。"))
                Text(AppText.text("掃描車牌才會請求相機權限；影像在手機辨識，不儲存或上傳。拒絕權限仍可手動選車。"))
                Text(AppText.text("通勤提示預設關閉。開啟後只在手機保存已儲存行程的識別碼與開始時間，最多 42 天；可在設定清除，關閉也會清除。"))
            } header: { SectionHeader(title: AppText.text("智慧輔助與相機"), symbol: "sparkles", color: .purple) }
            Section {
                Text(live.text("定位只在使用期間尋找附近站牌，可直接手動搜尋；位置不會傳到公車資料來源。"))
                Button(live.text("開啟系統設定")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                Text(AppText.text("定位為選用，只在使用 App 時尋找附近站牌、規劃行程與定位地圖。也能拒絕定位，手動選擇出發地、站牌或路線。App 不會將定位座標加入公車資料查詢。"))
                Text(AppText.text("地點搜尋與步行路線由 Apple 地圖提供；搜尋文字及路線起終點由 Apple 處理。"))
                Text(AppText.text("點選 Uber 時，上車地點與目的地會交給 Uber；不點選就不會傳送。"))
                Text(AppText.text("查上車與下車的門牌時，兩端的座標由 Apple 處理；App 不會把行程傳給 55688。"))
                Text(AppText.text("地圖供應者會收到目前畫面需要的圖磚請求及網路連線資訊，因此可能得知你正在查看的大致區域。"))
            } header: { SectionHeader(title: AppText.text("你的位置"), symbol: "location.fill", color: .blue) }
            Section {
                Text(AppText.text("搜尋別名、文字、外觀、既有搭車設定與共用車程資料會從 GitHub 下載。這個請求不包含定位或搜尋文字；GitHub 會收到一般網路連線資訊。"))
            } header: { SectionHeader(title: AppText.text("內容更新"), symbol: "arrow.down.circle.fill", color: .teal) }
            Section {
                Text(AppText.text("收藏站牌、最近目的地、最近查看與地圖偏好保存在此裝置。App 沒有帳號、廣告或跨 App 追蹤，也未加入分析 SDK。"))
                Text(AppText.text("常用行程與個人路線偏好也保存在手機。Pro 購買由 Apple 處理；App 只確認訂閱權限，不讀取付款卡片資料。"))
            } header: { SectionHeader(title: AppText.text("保存在手機"), symbol: "iphone", color: .gray) }
            Section {
                Text(AppText.text("公車資料來自臺北市公開資料服務；底圖由 OpenFreeMap 提供。服務商可能依自己的政策處理連線紀錄。"))
                Text(AppText.text("App 使用期間會預先取得臺北市全市即時車位，供自行車路線比較，並在手機保留近期報告。這個請求不包含你的位置、目的地或選取的站點。"))
                Link(AppText.text("OpenFreeMap 隱私政策"), destination: URL(string: "https://openfreemap.org/privacy/")!)
            } header: { SectionHeader(title: AppText.text("網路服務"), symbol: "network", color: .indigo) }
            Section {
                Text(AppText.text("透過 TestFlight 主動回報時，Apple 與開發者可能收到你提交的內容、截圖及診斷資訊。分享前請留意截圖是否包含你的位置。"))
            } header: { SectionHeader(title: AppText.text("測試回饋"), symbol: "ladybug.fill", color: .pink) }
            Section {
                Text(AppText.text("可在 iPhone 系統設定關閉定位。刪除 App 可移除其本機收藏與偏好。"))
                Link(AppText.text("完整隱私政策"), destination: URL(string: "https://rio10255254.github.io/TaipeiBus/privacy.html")!)
                Link(AppText.text("支援與聯絡"), destination: URL(string: "https://rio10255254.github.io/TaipeiBus/support.html")!)
            } header: { SectionHeader(title: AppText.text("管理權限"), symbol: "gearshape.fill", color: .gray) }
        }
        .navigationTitle(AppText.text("隱私權說明")).navigationBarTitleDisplayMode(.inline)
    }
}

private struct LicenseView: View {
    @Environment(\.liveSettings) private var live
    private var licenses: String {
        guard let url = Bundle.main.url(forResource: "Licenses", withExtension: "txt") else { return "授權文件未載入" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? "授權文件未載入"
    }
    var body: some View {
        ScrollView { Text(licenses).liveFont(.caption).textSelection(.enabled).padding() }
            .navigationTitle(AppText.text("開源授權")).navigationBarTitleDisplayMode(.inline)
    }
}

func distanceLabel(_ meters: Double) -> String {
    meters >= 1_000 ? String(format: "%.1f km", meters / 1_000) : "\(Int(meters.rounded())) m"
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

/// How the voice assistant looks: a glow around the edge over the map, or a full screen.
private struct VoiceStyleSettings: View {
    @AppStorage(VoiceStyle.key) private var style = VoiceStyle.glow.rawValue
    var body: some View {
        Section {
            VoiceStylePicker(selection: $style)
                .listRowInsets(EdgeInsets(top: 8, leading: Metrics.margin, bottom: 12, trailing: Metrics.margin))
                .accessibilityIdentifier("voice-style-picker")
        } header: {
            SectionHeader(title: AppText.text("語音助理樣式"), symbol: "sparkles", color: .purple)
        }
    }
}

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

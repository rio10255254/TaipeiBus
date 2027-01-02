import SwiftUI
import MapKit
import TransitCore

struct JourneyPlanningView: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    @ObservedObject var location: LocationService
    @Binding var showingItinerary: Bool
    let compact: Bool
    let expand: () -> Void
    let collapse: () -> Void
    @StateObject private var search = PlaceSearch()
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var editingOrigin = false
    @State private var editingDestination: Bool
    @State private var resolving = false
    @State private var searchError: String?
    @State private var resolveTask: Task<Void, Never>?
    @State private var resolveToken = UUID()
    @State private var resolvingQuery = ""
    /// The suggestion being looked up, so the row that was tapped shows it is working.
    @State private var resolvingRow: Int?
    @State private var stationResults: [Station] = []
    @State private var stationResultQuery = ""
    @State private var showingRankingInfo = false
    @State private var searchReturnToItinerary = false
    @State private var showingPro = false
    @State private var showingSaveJourney = false
    @State private var showingTripPreference = false
    @ObservedObject private var assistant: JourneyAssistantSession
    @ObservedObject private var assistantRecents = AssistantRecents.shared
    @State private var assistantAvailable = OnDeviceJourneyAssistant.plannerUnavailableReason() == nil
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { InterfaceMotion.reduced(systemReduceMotion) }

    /// The width of the panel, which its title bar has to share with the buttons at both ends.
    @State private var barWidth: CGFloat = 375
    private var spacious: Bool { dynamicTypeSize.isAccessibilitySize || live.appearance.textScale > 1.25 }
    init(model: TransitAppModel, planner: JourneyPlannerModel, location: LocationService, showingItinerary: Binding<Bool>,
         compact: Bool, expand: @escaping () -> Void, collapse: @escaping () -> Void) {
        self.model = model; self.planner = planner; self.location = location; assistant = model.assistant
        _showingItinerary = showingItinerary
        self.compact = compact; self.expand = expand; self.collapse = collapse
        // Start on the page the sheet will actually show. Starting on place search and flipping
        // in onAppear animated a squeezed search page into every itinerary opening.
        _editingDestination = State(initialValue: planner.destination == nil)
    }

    private var searchingPlaces: Bool { editingOrigin || editingDestination }
    private var scale: CGFloat { CGFloat(live.appearance.spacingScale) }
    private var fieldShape: RoundedRectangle { RoundedRectangle(cornerRadius: Metrics.fieldRadius * CGFloat(live.appearance.cornerScale), style: .continuous) }
    /// A titled group in search results; it lines up with the text inside the fields above.
    private func sectionHeader(_ text: String) -> some View {
        Text(text).liveFont(.footnote, weight: .semibold).foregroundStyle(MapChrome.secondaryText)
            .padding(.top, (Metrics.section - Metrics.gap) * scale).padding(.horizontal, Metrics.inset)
    }
    /// The steps page shows one route only, so a better one found meanwhile is offered above its action.
    @ViewBuilder private var betterRouteOffer: some View {
        if let better = planner.better, let option = planner.options.first(where: { $0.id == better.id }) {
            Button {
                model.clearWalkingMap(); planner.select(option); showingItinerary = false; collapse()
            } label: {
                HStack(spacing: 8) {
                    Text(AppText.text("有更好的路線")).liveFont(.subheadline, weight: .semibold)
                    BetterRouteTag(gain: better.gain)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").liveFont(.caption, weight: .semibold).foregroundStyle(MapChrome.secondaryText)
                }.padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 46)
                    // Opaque: the steps scroll behind this row.
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: live.shape(.row))
                    .modifier(BetterRouteOutline(active: true, corner: .row))
                    .contentShape(live.shape(.row))
            }.buttonStyle(PhonePressStyle()).foregroundStyle(.primary)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("journey-better-route")
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
    /// Plans the same destination again from where the rider is, and shows the new routes on the map.
    private func startFromHere() {
        Haptics.selection()
        model.clearWalkingMap(); showingItinerary = false; collapse()
        planner.useLocation(location.usableCoordinate, metadata: model.metadata); location.request()
    }
    /// 「出發」 from the steps: the one thing to press, or beside 「提醒我」 for who would rather go early.
    private func startButton(prominent: Bool) -> some View {
        Button {
            planner.begin()
            guard planner.started else { return }
            if case .walk(let index) = planner.currentStep { model.showWalkOnMap(index) }
            dismiss()
        } label: {
            Label(AppText.text("出發"), systemImage: "location.fill")
                .liveFont(.body, weight: .bold).lineLimit(1).frame(maxWidth: .infinity, minHeight: 52)
        }.buttonStyle(MapActionStyle(prominent: prominent, tint: prominent ? MapChrome.go : nil)).accessibilityIdentifier("journey-start-navigation")
            .disabled(planner.selected.map { !planner.canUse($0) } ?? true)
    }
    /// One step back from the steps, or from choosing another place for a trip that is already planned.
    private func goBack() {
        guard searchingPlaces else {
            model.clearWalkingMap(); showingItinerary = false; collapse()
            model.focusMap(.journey(planner.mapCoordinates))
            return
        }
        focused = false; resolveTask?.cancel(); search.cancel()
        resolving = false; editingOrigin = false; editingDestination = false
        showingItinerary = searchReturnToItinerary; searchReturnToItinerary = false
        if !planner.started { if showingItinerary { expand() } else { collapse() } }
    }
    private var searchContext: Coordinate? {
        planner.usingLocation ? location.usableCoordinate ?? location.displayCoordinate : planner.origin?.coordinate
    }
    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: (searchingPlaces || compact ? Metrics.gap : Metrics.margin) * scale) {
                    if searchingPlaces { searchCard }
                    else if !planner.started && !showingItinerary {
                        if spacious { routeEndpoints }
                    }
                    AssistantInlineStatus(session: assistant)
                    if searchingPlaces { placeSearch }
                    else {
                        if planner.started || showingItinerary {
                            JourneyItineraryView(model: model, planner: planner, showMap: {
                                if planner.started { dismiss() }
                                else { showingItinerary = false; collapse() }
                            })
                        } else {
                            if planner.destination != nil { TripConditionsBar(model: model, planner: planner, session: assistant) { showingTripPreference = true } }
                            JourneyOptionsView(model: model, planner: planner, collapse: {
                                showingItinerary = false; collapse()
                            }, compact: compact, expand: expand, showSteps: {
                                showingItinerary = true; expand()
                            }, go: { option in
                                // Apple Maps' Go: start the shown option straight from its card.
                                planner.select(option); planner.begin()
                                guard planner.started else { return }
                                if case .walk(let index) = planner.currentStep { model.showWalkOnMap(index) }
                                dismiss()
                            }, away: model.tripStartsElsewhere, startHere: startFromHere)
                        }
                    }
                }.padding(.horizontal, 16 * CGFloat(live.appearance.spacingScale)).padding(.vertical, 12 * CGFloat(live.appearance.spacingScale))
                    .smoothChanges(searchingPlaces)
                    .smoothChanges(showingItinerary)
                    .smoothChanges(model.language)
                    .smoothChanges(assistant.busy)
                    .id("journey-scroll-top")
            }
            .onChange(of: showingItinerary) { _, showing in
                guard showing, !planner.started else { return }
                DispatchQueue.main.async {
                    guard showingItinerary, !planner.started else { return }
                    // The route card may have been scrolled to Go. Details begin at their
                    // destination and total, rather than inheriting that preview offset.
                    scroll.scrollTo("journey-scroll-top", anchor: .top)
                }
            }
            }
            .scrollDismissesKeyboard(.interactively)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if $0 > 0 { barWidth = $0 } }
            .modifier(BetterRouteAlerts(planner: planner))
            .bottomActionBar(!searchingPlaces && showingItinerary && !planner.started && planner.selected != nil) {
                VStack(spacing: 10) {
                betterRouteOffer
                if let option = planner.selected, let leave = model.laterDeparture(option) {
                    (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))) {
                        DepartureReminderButton(model: model, reminders: model.departures, option: option, leave: leave, wide: true)
                        // Who would rather go early still can.
                        if planner.scheduledDeparture == nil, !option.taxiOnly, !model.tripStartsElsewhere {
                            startButton(prominent: false).frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 112)
                        }
                    }
                } else if model.tripStartsElsewhere {
                    Button(action: startFromHere) {
                        Label(AppText.text("從目前位置出發"), systemImage: "location.fill")
                            .liveFont(.body, weight: .bold).frame(maxWidth: .infinity, minHeight: 52)
                    }.buttonStyle(MapActionStyle(prominent: true)).accessibilityIdentifier("journey-start-here")
                } else if let option = planner.selected, option.taxiOnly {
                    // The same two as on the map once the trip is under way: get a car, or sit in one already.
                    (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))) {
                        TaxiCallButton(call: TaxiCall(planner, option: option, index: 0), date: planner.clock(Date())) {
                            Label(taxiCallTitle, systemImage: "car.fill").lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity, minHeight: 52)
                        }.buttonStyle(MapActionStyle(prominent: true, tint: MapChrome.go)).accessibilityIdentifier("journey-call-taxi")
                        Button {
                            planner.begin()
                            guard planner.started else { return }
                            planner.boardCar(); dismiss()
                        } label: {
                            Text(AppText.text("已上車")).lineLimit(1).frame(maxWidth: .infinity, minHeight: 52)
                        }.buttonStyle(MapActionStyle()).accessibilityIdentifier("journey-aboard")
                    }.liveFont(.body, weight: .bold).disabled(!planner.canUse(option))
                } else {
                    startButton(prominent: true)
                }
                }.smoothChanges(planner.better)
            }
            .navigationTitle(editingOrigin ? AppText.text("出發地") : searchingPlaces ? AppText.text("目的地") : planner.started || showingItinerary ? AppText.text("行程") : AppText.text("路線"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !searchingPlaces, !showingItinerary, !planner.started, !spacious {
                    ToolbarItem(placement: .principal) { titleEnds }
                }
                // The same corners on every page: what leads back on the left, the cross that leaves on the right.
                if planner.started, !searchingPlaces {
                    ToolbarItem(placement: .cancellationAction) { Button(live.text("更改")) { edit(origin: false) } }
                } else if searchingPlaces ? planner.destination != nil : showingItinerary {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: goBack) { BarGlyph(symbol: "chevron.backward") }
                            .accessibilityLabel(live.text(searchingPlaces ? "取消" : "返回路線")).accessibilityIdentifier("journey-back")
                    }
                }
                if searchingPlaces, planner.destination == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button { dismiss() } label: { BarGlyph(symbol: "xmark") }
                            .accessibilityLabel(live.text("取消")).accessibilityIdentifier("journey-back")
                    }
                }
                if !searchingPlaces {
                    ToolbarItem(placement: .confirmationAction) {
                        if planner.started {
                            Button { dismiss() } label: { BarGlyph(symbol: "xmark") }
                                .accessibilityLabel(live.text("返回地圖")).accessibilityIdentifier("journey-back")
                        } else {
                            Button { model.finishJourney(); dismiss() } label: { BarGlyph(symbol: "xmark") }
                                .accessibilityLabel(AppText.text("關閉路線"))
                                .accessibilityIdentifier("journey-close")
                        }
                    }
                    if !planner.started, !showingItinerary {
                        ToolbarItem(placement: .topBarLeading) {
                            Menu {
                                Button(AppText.text("重新比較路線")) { planner.refreshRecommendations() }
                                Button(AppText.text("推薦順序說明")) { showingRankingInfo = true }
                                Button(AppText.text("儲存行程")) {
                                    if model.purchases.hasPro { showingSaveJourney = true } else { showingPro = true }
                                }.accessibilityIdentifier("journey-save-pro").disabled(planner.selected == nil)
                                Button(AppText.text("個人路線偏好")) {
                                    if model.purchases.hasPro { showingTripPreference = true } else { showingPro = true }
                                }.accessibilityIdentifier("journey-preference-pro")
                                Button(live.text("其他交通方式")) { planner.openAppleTransit() }
                            } label: { BarGlyph(symbol: "ellipsis") }
                                .accessibilityLabel(live.text("更多行程選項"))
                                .accessibilityIdentifier("journey-plan-more")
                        }
                    }
                }
            }
        }
        .alert(AppText.text("推薦順序"), isPresented: $showingRankingInfo) {
            Button(AppText.text("知道了"), role: .cancel) {}
        } message: {
            Text(AppText.text("推薦路線兼顧總時間、少走路與少轉乘；快要開走、可能趕不上的車會往後排。抵達時間已包含走路、候車與搭車。"))
        }
        .sheet(isPresented:$showingPro) { ProPurchaseView(purchases:model.purchases) }
        .sheet(isPresented:$showingSaveJourney) { SaveJourneyView(model:model) }
        .sheet(isPresented:$showingTripPreference) { TripPreferenceView(model:model) }
        .modifier(OnlineConsentAlert(session: assistant, inSheet: false))
        .sheet(isPresented: $assistant.presented, onDismiss: { assistant.dismissed() }) {
            AIJourneyAssistantView(session: assistant, model: model)
        }
        // A request reached the route screen: show its routes.
        .onChange(of: assistant.plannedCount) { _, _ in
            focused = false; query = ""; editingOrigin = false; editingDestination = false; showingItinerary = false; collapse()
        }
        .bikeStationDetails(model: model)
        // The typing sheet listens in place; everywhere else speaking opens the voice screen.
        .modifier(VoiceAssistantPresenter(session: assistant, enabled: !assistant.presented))
        .onChange(of: model.pendingAssistantRequest, initial: true) { _, text in
            guard let text, assistantAvailable else { return }
            model.pendingAssistantRequest = nil
            openAssistant(text)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { assistantAvailable = OnDeviceJourneyAssistant.plannerUnavailableReason() == nil }
        }
        .onChange(of: AppLanguage.current) { _, _ in
            assistantAvailable = OnDeviceJourneyAssistant.plannerUnavailableReason() == nil
        }
        .onAppear {
            assistantAvailable = OnDeviceJourneyAssistant.plannerUnavailableReason() == nil
            search.setRules(vocabulary: model.vocabulary, settings: model.liveSettings.search, revision: model.liveSettings.revision)
            search.setContext(searchContext)
            editingDestination = planner.destination == nil
            if planner.origin == nil && planner.usingLocation {
                planner.useLocation(location.usableCoordinate, metadata: model.metadata)
                if location.usableCoordinate == nil { location.request() }
            }
            focused = editingDestination
            // The voice screen started on the map and needs the sheet: open it once this panel is up.
            if assistant.reopenSheetInPanel {
                assistant.reopenSheetInPanel = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { assistant.presented = true }
            }
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--preview-journey-search") {
                focused = false
                let arguments = ProcessInfo.processInfo.arguments
                if let index = arguments.firstIndex(of: "--preview-search-query"), arguments.indices.contains(index + 1) { query = arguments[index + 1] }
                else { query = "臺北車站" }
            }
#endif
        }
        .onChange(of: query) { _, value in
            if resolving && value != resolvingQuery {
                resolveTask?.cancel(); resolveToken = UUID(); resolving = false; search.cancel()
            }
            searchError = nil; search.update(value)
        }
        .onChange(of: planner.options.count) { _, count in
            if count > 0, !searchingPlaces, !planner.started, !showingItinerary { focused = false }
        }
        .onChange(of: location.revision) { _, _ in search.setContext(searchContext) }
        .onChange(of: model.liveSettings.revision) { _, _ in
            search.setRules(vocabulary: model.vocabulary, settings: model.liveSettings.search, revision: model.liveSettings.revision)
        }
        .onDisappear { resolveTask?.cancel(); search.cancel() }
        .task(id: query + ":" + model.stationSearchContextKey) {
            let text = query
            let matches = await model.findStations(query: text, limit: text.isEmpty ? 3 : model.liveSettings.search.resultLimit)
            guard !Task.isCancelled else { return }
            stationResults = matches; stationResultQuery = text
            search.setStationHints(matches)
        }
    }
    private var routeEndpoints: some View {
        VStack(spacing: 0) {
            Button { edit(origin: true) } label: {
                HStack(spacing: 12) {
                    Image(systemName: planner.usingLocation ? "location.circle.fill" : "mappin.circle.fill")
                        .foregroundStyle(.blue).liveFont(.title2).frame(minWidth: Metrics.icon)
                    Text(planner.origin?.localizedName ?? AppText.text("選擇出發地"))
                        .frame(maxWidth: .infinity, alignment: .leading).lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.down").liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                }.frame(minHeight: 48).contentShape(Rectangle())
            }.accessibilityIdentifier("journey-edit-origin")
            Divider().padding(.leading, Metrics.icon + 12)
            Button { edit(origin: false) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "mappin.circle.fill").foregroundStyle(.red).liveFont(.title2).frame(minWidth: Metrics.icon)
                    Text(planner.destination?.localizedName ?? AppText.text("目的地"))
                        .frame(maxWidth: .infinity, alignment: .leading).lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.down").liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                }.frame(minHeight: 48).contentShape(Rectangle())
            }.accessibilityIdentifier("journey-edit-destination")
        }.liveFont(.subheadline, weight: .medium).foregroundStyle(.primary).buttonStyle(PhonePressStyle())
            .padding(.horizontal, Metrics.inset).padding(.vertical, 2)
            .background(Color(uiColor: .tertiarySystemFill), in: fieldShape)
    }
    /// Both ends of the trip in the title bar: they say more than the word 「路線」 did, and take no height of their own.
    private var titleEnds: some View {
        HStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                endsRow(origin: true, whole: true)
                // A long destination is worth more than the words 「目前位置」 beside their own symbol.
                if planner.usingLocation { endsRow(origin: false, whole: true) }
                endsRow(origin: !planner.usingLocation, whole: false)
            }
        }
        .liveFont(.subheadline, weight: .semibold).foregroundStyle(.primary).buttonStyle(PhonePressStyle())
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        // Between the round buttons at both ends of the bar.
        .frame(width: max(170, barWidth - 148))
    }
    private func endsRow(origin named: Bool, whole: Bool) -> some View {
        let from = planner.origin?.localizedName ?? AppText.text("選擇出發地"), to = planner.destination?.localizedName ?? AppText.text("目的地")
        return HStack(spacing: 0) {
            Button { edit(origin: true) } label: {
                HStack(spacing: 4) {
                    Image(systemName: planner.usingLocation ? "location.circle.fill" : "mappin.circle.fill").foregroundStyle(.blue)
                    if named { Text(from).lineLimit(1).fixedSize(horizontal: whole, vertical: false) }
                }.padding(.leading, 12).padding(.trailing, 6).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }.accessibilityLabel(from).accessibilityHint(AppText.text("出發地")).accessibilityIdentifier("journey-edit-origin")
            Image(systemName: "arrow.right").liveFont(.caption2, weight: .bold).foregroundStyle(MapChrome.secondaryText).accessibilityHidden(true)
            Button { edit(origin: false) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "mappin.circle.fill").foregroundStyle(.red)
                    Text(to).lineLimit(1).minimumScaleFactor(whole ? 1 : 0.8).fixedSize(horizontal: whole, vertical: false)
                }.padding(.leading, 6).padding(.trailing, 12).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }.accessibilityLabel(to).accessibilityHint(AppText.text("目的地")).accessibilityIdentifier("journey-edit-destination")
        }
    }
    /// Both ends of the trip in one card, as on the route page: the end being chosen is the field, the other
    /// keeps its place above or below it.
    private var searchCard: some View {
        VStack(spacing: 0) {
            // By name, so the field stays the same one, with its keyboard, when the other end is chosen instead.
            ForEach(editingOrigin ? ["field", "other"] : ["other", "field"], id: \.self) { row in
                Group { if row == "field" { searchField } else { otherEnd } }
                    .overlay(alignment: .top) {
                        if (row == "field") != editingOrigin { Divider().padding(.leading, Metrics.inset + Metrics.icon + 12).allowsHitTesting(false) }
                    }
            }
        }
        .background(Color(uiColor: .tertiarySystemFill), in: fieldShape)
        .animation(reduceMotion ? nil : InterfaceMotion.content, value: resolving || search.searching)
        .animation(reduceMotion ? nil : InterfaceMotion.content, value: query.isEmpty)
        .animation(reduceMotion ? nil : InterfaceMotion.content, value: editingOrigin)
    }
    @ViewBuilder private var otherEnd: some View {
        if editingOrigin {
            Button { edit(origin: false) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "mappin.circle.fill").foregroundStyle(.red).liveFont(.title2).frame(minWidth: Metrics.icon)
                    Text(planner.destination?.localizedName ?? AppText.text("目的地")).liveFont(.subheadline, weight: .medium).lineLimit(1)
                        .foregroundStyle(planner.destination == nil ? MapChrome.secondaryText : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.padding(.horizontal, Metrics.inset).frame(minHeight: Metrics.field).contentShape(Rectangle())
            }.buttonStyle(PhonePressStyle()).accessibilityIdentifier("journey-search-other-end")
        } else { originRow }
    }
    private var originRow: some View {
        Button { edit(origin: true) } label: {
            HStack(spacing: 12) {
                Image(systemName: planner.usingLocation ? "location.circle.fill" : "mappin.circle.fill")
                    .foregroundStyle(.blue).liveFont(.title2).frame(minWidth: Metrics.icon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(planner.origin?.localizedName ?? (location.requesting ? AppText.text("取得位置中") : AppText.text("選擇出發地")))
                        .liveFont(.subheadline, weight: .medium).lineLimit(1)
                    if planner.origin == nil, let message = location.message {
                        Text(live.text(message)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(1).minimumScaleFactor(0.8)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.down").liveFont(.caption, weight: .semibold).foregroundStyle(MapChrome.secondaryText)
            }
            .padding(.horizontal, Metrics.inset).frame(minHeight: Metrics.field).contentShape(Rectangle())
        }.buttonStyle(PhonePressStyle()).accessibilityIdentifier("journey-search-other-end")
    }
    /// A sentence such as 「騎單車去台大」 typed in the ordinary search box is understood, not searched.
    private var understandsSentence: Bool { speaksSentence && AssistantSentence.looksLikeRequest(query) }
    /// The search box plans a sentence, said into its microphone or typed.
    private var speaksSentence: Bool {
        assistantAvailable && model.liveSettings.display.sentencePlanning && !editingOrigin && !planner.started
    }
    /// A typed question goes to the voice assistant (Pro) as a said one does; a sentence is planned; the rest is searched.
    private func submit() {
        if speaksSentence, AssistantSentence.asksQuestion(query), model.voiceChat.handlesMicrophone {
            let value = query; focused = false; query = ""
            model.voiceChat.start(saying: value)
        } else if understandsSentence { openAssistant(query) } else { resolve(text: query) }
    }
    /// What was said into the search box goes where it belongs: a question about buses, stops or the
    /// city (「307 還要多久」) to the voice assistant, which opens with it; a trip or a place is planned at
    /// once, with the other ways it was heard for the model to weigh; without the planner it is searched.
    private func hearSearch(_ text: String, others: [String]) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if AssistantSentence.asksQuestion(value), VoiceConversation.available, VoiceConversation.consent != false {
            JourneyDiagnostics.shared.record("voice search to assistant")
            model.voiceChat.start(saying: value, heard: others)
            return
        }
        query = value
        if assistantAvailable {
            JourneyDiagnostics.shared.record("voice search to planner")
            focused = false; assistant.run(value, heard: others)
        } else {
            resolve(text: value)
        }
    }
    /// A sentence is understood right here; only a question or a problem opens the sheet.
    private func openAssistant(_ text: String?) {
        focused = false
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { assistant.run(text) } else { assistant.open() }
    }
    private var searchField: some View {
        HStack(spacing: 12) {
            Image(systemName: "mappin.circle.fill").foregroundStyle(editingOrigin ? Color.blue : .red).liveFont(.title2).frame(minWidth: Metrics.icon)
            // The longer hint shrank to nothing at the largest sizes.
            TextField(dynamicTypeSize.isAccessibilitySize ? AppText.text(editingOrigin ? "出發地" : "目的地")
                      : editingOrigin ? AppText.text("出發地、地址或站名")
                      : assistantAvailable && !planner.started ? AppText.text("地點，或一句話：騎單車去台大") : AppText.text("地點、地址或站名"), text: $query)
                .accessibilityIdentifier("journey-search-field")
                .focused($focused).submitLabel(.search).autocorrectionDisabled()
                .onSubmit { submit() }
            if resolving || search.searching { ProgressView().transition(.opacity) }
            else if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(MapChrome.secondaryText).frame(width: 44, height: 44).contentShape(Rectangle()) }
                    .padding(.trailing, -12)
                    .accessibilityLabel(live.text("清除搜尋"))
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
            else if speaksSentence {
                // Say it, as in any search box: a trip or a place is planned right here, a question goes
                // to the voice assistant.
                Button { focused = false; assistant.listen(inline: true) { text, others in hearSearch(text, others: others) } } label: {
                    Image(systemName: "mic.fill").foregroundStyle(MapChrome.secondaryText).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).disabled(assistant.busy)
                .accessibilityLabel(AppText.text("用說的搜尋")).accessibilityIdentifier("journey-search-voice")
                .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
        }.padding(.horizontal, Metrics.inset).frame(minHeight: Metrics.field)
    }
    private var placeSearch: some View {
        VStack(alignment: .leading, spacing: Metrics.gap * scale) {
            if let error = searchError ?? search.error {
                Label(live.text(error), systemImage: "magnifyingglass")
                    .liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            // One clear action for what was typed: plan the sentence, or search the place.
            if understandsSentence, !assistant.busy {
                typedRow(AppText.text("規劃「%@」", query), symbol: "sparkles", id: "journey-understand-sentence") { openAssistant(query) }
                typedRow(AppText.text("只搜尋地點"), symbol: "magnifyingglass", id: "journey-search-typed") { resolve(text: query) }
            } else if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                typedRow(AppText.text("搜尋「%@」", query), symbol: "magnifyingglass", id: "journey-search-typed") { resolve(text: query) }
            }
            // Choosing the start again: where the rider stands is the first answer.
            if editingOrigin, !planner.usingLocation, query.isEmpty {
                typedRow(AppText.text("目前位置"), symbol: "location.fill", id: "journey-origin-here") {
                    planner.useLocation(location.usableCoordinate, metadata: model.metadata); location.request()
                    editingOrigin = false; editingDestination = planner.destination == nil; query = ""
                    if editingDestination { focused = true } else { focused = false; collapse() }
                }
            }
            if query.isEmpty {
                if speaksSentence, !assistantRecents.items.isEmpty {
                    // Zero typing: one row of what was said before.
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Metrics.tight) {
                            ForEach(assistantRecents.items.prefix(6), id: \.self) { text in
                                Button { openAssistant(text) } label: {
                                    Label(text, systemImage: "clock.arrow.circlepath").font(.subheadline).lineLimit(1)
                                        .padding(.horizontal, 12).frame(minHeight: Metrics.chip)
                                        .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                                }.buttonStyle(PhonePressStyle()).foregroundStyle(.primary).accessibilityIdentifier("journey-recent-request")
                                    .contextMenu { Button(AppText.text("從最近說過移除"), role: .destructive) { assistantRecents.remove(text) } }
                            }
                        }
                    }
                    // Scrolls to the panel's edges instead of being cut off at its margin.
                    .contentMargins(.horizontal, Metrics.margin * scale, for: .scrollContent)
                    .padding(.horizontal, -Metrics.margin * scale)
                }
                if !editingOrigin, !planner.started {
                    CommuteHabitSuggestions(habits: model.commuteHabits, library: model.commutes) { saved in
                        Haptics.selection(); model.previewSavedJourney(saved)
                        focused = false; editingDestination = false; showingItinerary = false; collapse()
                    }
                    JourneySavedShortcuts(model: model) { saved in
                        Haptics.selection(); model.previewSavedJourney(saved)
                        focused = false; editingDestination = false; showingItinerary = false; collapse()
                    }
                }
                if !editingOrigin && !planner.recentPlaces.isEmpty {
                    sectionHeader(live.text("最近目的地"))
                    ForEach(planner.recentPlaces) { place in
                        placeButton(place, symbol: "clock")
                            .contextMenu { Button(AppText.text("從最近目的地移除"), role: .destructive) { planner.removeRecentPlace(place.id) } }
                    }
                }
                if !editingOrigin && live.display.quickDestinations {
                    JourneyChainLayout(spacing: 8) {
                        ForEach(live.quickDestinations, id: \.self) { name in
                            Button(name) { query = name; resolve(text: name) }.liveFont(.subheadline)
                                .padding(.horizontal, 12 * CGFloat(live.appearance.spacingScale)).frame(minHeight: 44)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                        }
                    }.padding(.top, 8 * CGFloat(live.appearance.spacingScale))
                }
            }
            if !search.places.isEmpty {
                sectionHeader(live.text("地點搜尋結果"))
                ForEach(search.places) { place in placeButton(place, symbol: "mappin.circle.fill") }
            }
            if !search.suggestions.isEmpty && search.places.isEmpty { sectionHeader(live.text("地點")) }
            ForEach(Array((search.places.isEmpty ? Array(search.suggestions.prefix(6)) : []).enumerated()), id: \.offset) { row, completion in
                Button { resolvingRow = row; resolve(text: completion.title, completion: completion) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "mappin.circle").liveFont(.title2).foregroundStyle(MapChrome.secondaryText).frame(width: Metrics.icon)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(completion.title).liveFont(.body, weight: .medium)
                            Text(completion.subtitle).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if resolving, resolvingRow == row { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.up.left").liveFont(.caption).foregroundStyle(.tertiary) }
                    }.padding(.horizontal, Metrics.inset).frame(maxWidth: .infinity, minHeight: Metrics.row, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(RowPressStyle(bleed: 0)).disabled(resolving)
                Divider().padding(.leading, Metrics.inset + Metrics.icon + 12)
            }
            let stations = stationResultQuery == query ? stationResults : []
            if !stations.isEmpty { sectionHeader(live.text("車站與站牌")) }
            ForEach(StationSearch.groups(stations)) { group in
                DisclosureGroup {
                ForEach(group.stations) { station in
                    Button {
                        choose(TravelPlace(name: station.name, address: station.localizedPlace, coordinate: station.coordinate, englishName: station.englishName))
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: station.mode.symbol).foregroundStyle(MapChrome.secondaryText).symbolFrame(22)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(station.localizedBearing.isEmpty ? station.localizedName : station.localizedBearing).liveFont(.subheadline, weight: .medium)
                                Text(station.address.isEmpty ? station.localizedName : station.mode.isTrain ? AppText.text(station.address) : station.address).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(2)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").liveFont(.caption).foregroundStyle(.tertiary)
                        }.frame(minHeight: 52).contentShape(Rectangle())
                    }.buttonStyle(RowPressStyle(bleed: 4)).disabled(resolving)
                }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: (group.stations.first { $0.mode != .bus } ?? group.stations[0]).mode.symbol).foregroundStyle(MapChrome.secondaryText).symbolFrame(22)
                        BilingualName(chinese: group.name, english: group.localizedName).liveFont(.body, weight: .medium).foregroundStyle(Color.primary)
                        Spacer(minLength: 4)
                        Text(AppText.text("%@ 處", group.stations.count)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                    }.frame(minHeight: 44)
                }.padding(.horizontal, Metrics.inset).accessibilityIdentifier("journey-stations-" + group.name)
            }
        }
    }
    private func typedRow(_ title: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 12) {
                    Image(systemName: symbol).liveFont(.body, weight: .semibold).foregroundStyle(MapChrome.secondaryText).frame(width: Metrics.icon)
                    Text(title).liveFont(.body, weight: .medium).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                }.padding(.horizontal, Metrics.inset).frame(minHeight: Metrics.field).contentShape(Rectangle())
            }.buttonStyle(RowPressStyle(bleed: 0)).disabled(resolving).accessibilityIdentifier(id)
            Divider().padding(.leading, Metrics.inset + Metrics.icon + 12)
        }
    }
    private func placeButton(_ place: TravelPlace, symbol: String) -> some View {
        Button { choose(place) } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).liveFont(.title3).foregroundStyle(MapChrome.secondaryText).symbolFrame(24, as: .title3)
                VStack(alignment: .leading, spacing: 3) {
                    BilingualName(chinese: place.name, english: place.englishName ?? AppText.text(place.name)).liveFont(.body, weight: .medium)
                    if !place.address.isEmpty { Text(place.address).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(1) }
                    if !place.coordinate.isInTaiwan { Text(live.text("目前只規劃台灣本島")).liveFont(.caption).foregroundStyle(MapChrome.secondaryText) }
                }
                Spacer(); Image(systemName: "chevron.right").liveFont(.caption).foregroundStyle(.tertiary)
            }.padding(.horizontal, Metrics.inset).frame(minHeight: Metrics.row).contentShape(Rectangle())
        }.buttonStyle(RowPressStyle(bleed: 0)).disabled(resolving)
    }
    private func edit(origin: Bool) {
        searchReturnToItinerary = showingItinerary || planner.started
        expand()
        resolveTask?.cancel(); resolveToken = UUID(); search.cancel(); resolving = false
        editingOrigin = origin; editingDestination = !origin; showingItinerary = false; query = ""; searchError = nil; focused = true
        search.setContext(searchContext)
    }
    private func resolve(text: String, completion: MKLocalSearchCompletion? = nil) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        resolveTask?.cancel(); resolveToken = UUID(); let token = resolveToken
        if completion == nil { resolvingRow = nil }
        resolving = true; resolvingQuery = query; searchError = nil
        resolveTask = Task {
            do {
                var places = try await search.find(text: text, completion: completion)
                guard !Task.isCancelled, token == resolveToken else { return }
                // Nothing found: with online understanding on, ask what the place is officially called.
                if places.isEmpty, completion == nil, OnlineJourneyReader.enabled {
                    for name in await OnlineJourneyReader.rewrite(text, sentence: text, pro: model.purchases.hasPro) {
                        places = (try? await search.find(text: name)) ?? []
                        guard !Task.isCancelled, token == resolveToken else { return }
                        if !places.isEmpty { break }
                    }
                }
                if completion != nil, let place = places.first { resolving = false; choose(place) }
                else if places.isEmpty {
                    // Said, not just shown: the field stays put, so a tap tells the rider to look.
                    withAnimation(reduceMotion ? nil : InterfaceMotion.content) { resolving = false; searchError = "找不到相符地點，試試地址或站牌" }
                    Haptics.warning()
                }
                else { resolving = false; focused = false }
            } catch {
                guard !Task.isCancelled, token == resolveToken else { return }
                withAnimation(reduceMotion ? nil : InterfaceMotion.content) {
                    resolving = false; searchError = "搜尋暫時無法連線，可改選站牌，或稍後重試。"
                }
                Haptics.warning()
            }
        }
    }
    private func choose(_ place: TravelPlace) {
        Haptics.selection()
        searchReturnToItinerary = false
        focused = false
        if editingOrigin { planner.setOrigin(place, metadata: model.metadata) }
        else { planner.setDestination(place, metadata: model.metadata, currentLocation: location.usableCoordinate) }
        editingOrigin = false; editingDestination = planner.destination == nil; query = ""
        search.cancel()
        if planner.destination != nil, planner.origin == nil { edit(origin: true) }
        else if planner.destination != nil { collapse() }
    }
}

/// On iOS 26 a half-height sheet is glass, and the trip card's buttons showed through the plates to
/// choose from. Earlier systems have a solid sheet of their own.
struct OpaqueSheet: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) { content.presentationBackground(Color(uiColor: .systemGroupedBackground)) } else { content }
    }
}

/// The one action that ends a scrolling page, pinned above the home indicator. On iOS 26 it is a
/// bar the page scrolls under with the system's soft edge; earlier it sits on a material band.
private struct BottomActionBar<Bar: View>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let presented: Bool
    let bar: Bar
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            content.safeAreaBar(edge: .bottom) {
                if presented { bar.padding(.horizontal, 20).padding(.vertical, 10) }
            }
        } else {
            content.safeAreaInset(edge: .bottom) {
                if presented { bar.padding(.horizontal, 20).padding(.vertical, 10).background(.regularMaterial) }
            }
        }
    }
}
private extension View {
    func bottomActionBar<Bar: View>(_ presented: Bool, @ViewBuilder bar: () -> Bar) -> some View {
        modifier(BottomActionBar(presented: presented, bar: bar()))
    }
}

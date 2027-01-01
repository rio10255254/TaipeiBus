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
            .bottomActionBar(!searchingPlaces && showingItinerary && !planner.started && planner.selected != nil && planner.scheduledDeparture == nil) {
                VStack(spacing: 10) {
                betterRouteOffer
                if model.tripStartsElsewhere {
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
                    Button {
                        planner.begin()
                        guard planner.started else { return }
                        if case .walk(let index) = planner.currentStep { model.showWalkOnMap(index) }
                        dismiss()
                    } label: {
                        Label(AppText.text("出發"), systemImage: "location.fill")
                            .liveFont(.body, weight: .bold).frame(maxWidth: .infinity, minHeight: 52)
                    }.buttonStyle(MapActionStyle(prominent: true, tint: MapChrome.go)).accessibilityIdentifier("journey-start-navigation")
                        .disabled(planner.selected.map { !planner.canUse($0) } ?? true)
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
            Text(AppText.text("推薦路線兼顧總時間、少走路與少轉乘；更快的路線會另外列出。抵達時間已包含走路、候車與搭車。"))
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
                            Image(systemName: station.mode.symbol).foregroundStyle(MapChrome.secondaryText).frame(width: 22)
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
                        Image(systemName: (group.stations.first { $0.mode != .bus } ?? group.stations[0]).mode.symbol).foregroundStyle(MapChrome.secondaryText).frame(width: 22)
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
                Image(systemName: symbol).liveFont(.title3).foregroundStyle(MapChrome.secondaryText).frame(width: 24)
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
                        Text(AppText.text("倒數以官方下一班到站時間為準。個別車輛的資料足夠時才顯示分鐘數，否則顯示位置與站數。"))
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

private struct OnboardSummary: View {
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

private struct OnboardStopsView: View {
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

/// On iOS 26 a half-height sheet is glass, and the trip card's buttons showed through the plates to
/// choose from. Earlier systems have a solid sheet of their own.
struct OpaqueSheet: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) { content.presentationBackground(Color(uiColor: .systemGroupedBackground)) } else { content }
    }
}

private struct BoardedVehiclePicker: View {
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
                } header: { Text(ride.route.localizedName + AppText.text(" · 往 ") + ride.route.localizedDestination(direction: ride.direction)) } footer: { Text(AppText.text("依車內或車身顯示的車牌選擇。")) }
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
                    DockLine(symbol: leg.bike == nil ? "figure.walk" : "bicycle", text: planner.walkingStatus(at: index) ?? leg.timeLabel).accessibilityIdentifier("walking-live-status")
                }
                JourneyBoardingView(model: model, ride: ride)
                if ride.route.mode == .bus {
                    TimelineView(.periodic(from: .now, by: 15)) { timeline in
                        CompanionBusRow(model: model, planner: planner, ride: ride,
                            reach: planner.stillWalking(at: index) ? leg.duration ?? 0 : 0, date: timeline.date)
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
                    }.buttonStyle(MapActionStyle(prominent: planner.drivingProgress?.arriving ?? true)).tripStageMatch("dock-primary").accessibilityIdentifier("car-left")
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
                    TimelineView(.periodic(from: .now, by: 15)) { timeline in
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

private struct JourneyDockSurface: ViewModifier {
    @Environment(\.liveSettings) private var live
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        let shape = live.shape(.card)
        content.padding(.horizontal, 16 * CGFloat(live.appearance.spacingScale)).padding(.top, 14)
            .padding(.bottom, 16)
            .background {
                if reduceTransparency || live.appearance.solidSurfaces { shape.fill(Color(uiColor: .secondarySystemBackground)) }
                else { shape.fill(.thickMaterial) }
            }
            .overlay { shape.strokeBorder(Color.primary.opacity(scheme == .dark ? 0.16 : 0.07), lineWidth: 0.6) }
            .shadow(color: .black.opacity(scheme == .dark ? 0.4 : 0.14), radius: 18, y: 6)
    }
}
extension View {
    func journeyDockSurface() -> some View { modifier(JourneyDockSurface()) }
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
    private var stillWalking: Bool { planner.stillWalking(at: index) }
    var body: some View {
        VStack(spacing: 6) {
            layout {
                if planner.selected?.walks.indices.contains(index) == true, planner.selected?.walks[index].internalTransfer != true, planner.leftCar != index {
                let cycling = planner.selected?.walks[index].bike != nil
                Button { model.showWalkOnMap(index) } label: {
                    Label(cycling ? live.text("騎到站牌") : planner.activeRide?.route.mode == .bus ? live.text("走到站牌") : live.text("走到車站"),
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

/// Route signs wrap as complete segments instead of shrinking a mixed trip into tiny text.
private struct JourneyChainLayout: Layout {
    var spacing: CGFloat = 6
    private func arrangement(_ subviews: Subviews, width: CGFloat) -> (sizes: [CGSize], points: [CGPoint], height: CGFloat) {
        var sizes: [CGSize] = [], points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for item in subviews {
            let natural = item.sizeThatFits(.unspecified)
            let size = natural.width > width ? item.sizeThatFits(ProposedViewSize(width:width,height:nil)) : natural
            if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            sizes.append(size); points.append(CGPoint(x:x,y:y))
            x += size.width + spacing; row = max(row,size.height)
        }
        return (sizes,points,y + row)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width + spacing }.reduce(0,+)
        return CGSize(width:width,height:arrangement(subviews,width:max(1,width)).height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        let result = arrangement(subviews,width:max(1,bounds.width))
        for index in subviews.indices {
            subviews[index].place(at:CGPoint(x:bounds.minX + result.points[index].x,y:bounds.minY + result.points[index].y),
                anchor:.topLeading,proposal:ProposedViewSize(width:result.sizes[index].width,height:result.sizes[index].height))
        }
    }
}

private struct JourneyRouteChain: View {
    let option: JourneyOption
    /// Walks and rides as symbols only, for a carousel page with room for one line.
    var condensed = false
    /// Only the vehicles, for a trip with so many changes that even the symbols need a second line.
    var ridesOnly = false
    /// Chinese riders know a line by its name (文湖線), which needs no train symbol beside it; the
    /// code comes back where names do not fit. English signs lead with the code.
    var codes = false
    /// The signs alone, for a trip with a train and two metros at its ends.
    var signsOnly = false
    /// How many rides are named: trains first, then the longest.
    var shown: Int? = nil
    private var visible: Set<Int> {
        guard let shown, shown < option.rides.count else { return Set(option.rides.indices) }
        let seconds = option.trip?.rideSeconds ?? []
        func weight(_ index: Int) -> Double { (option.rides[index].train != nil ? 1e6 : 0) + (seconds.indices.contains(index) ? seconds[index] : 0) }
        return Set(option.rides.indices.sorted { weight($0) > weight($1) }.prefix(shown))
    }
    private func named(_ route: BusRoute) -> Bool { !route.mode.isMetro || (!codes && AppLanguage.current != .english) }
    private func walks(_ index: Int) -> Bool { !ridesOnly && (option.walks[index].duration ?? 0) >= 30 }
    var body: some View {
        let visible = visible, first = visible.min() ?? 0
        JourneyChainLayout {
            // A walk still being measured already says that it is a walk.
            if option.walkingOnly, option.walks.allSatisfy({ $0.duration == nil }) {
                HStack(spacing: 4) {
                    Image(systemName: "figure.walk"); Text(AppText.text("步行即可"))
                }.liveFont(.subheadline, weight: .semibold).foregroundStyle(MapChrome.secondaryText)
            }
            ForEach(option.walks.indices, id: \.self) { index in
                if visible.contains(index) || walks(index) {
                HStack(spacing: 5) {
                if walks(index), let duration = option.walks[index].duration {
                    if index > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                    if let bike = option.walks[index].bike {
                        if bike.toPickupSeconds >= 30 {
                            time(bike.toPickupSeconds, symbol: "figure.walk")
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        time(bike.rideSeconds, symbol: "bicycle")
                            .accessibilityLabel(AppText.text("騎車 %@ 分", bike.ridingMinutes))
                            .accessibilityIdentifier("journey-chain-bike-\(index)")
                        if bike.fromDropoffSeconds >= 30 {
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            time(bike.fromDropoffSeconds, symbol: "figure.walk")
                        }
                    } else if option.taxiOnly {
                        // One figure alone only repeated the total: first the wait for the car, then the ride.
                        if option.walks[index].hailSeconds >= 30 {
                            time(option.walks[index].hailSeconds, symbol: "hourglass").accessibilityLabel(AppText.text("等車來"))
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        time(option.walks[index].drivingSeconds, symbol: "car.fill").accessibilityLabel(option.walks[index].timeLabel)
                    } else {
                        time(duration, symbol: option.walks[index].drives ? "car.fill" : "figure.walk")
                    }
                }
                if visible.contains(index) {
                    if index > first || walks(index) {
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                    let route = option.rides[index].route
                    RouteBadge(name: route.mode.isTrain ? route.chainName : named(route) ? route.localizedName : route.lineCode, tintName: route.name, compact: true)
                        .fixedSize(horizontal:true,vertical:false)
                    if !signsOnly, !route.mode.isMetro || !named(route) {
                        Image(systemName: route.mode.symbol)
                            .liveFont(.subheadline, weight: .semibold).foregroundStyle(.primary).accessibilityHidden(true)
                    }
                }
                }.fixedSize(horizontal:true,vertical:false)
                }
            }
            if visible.count < option.rides.count {
                Text("+\(option.rides.count - visible.count)").liveFont(.subheadline, weight: .semibold).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
                    .accessibilityLabel(AppText.text("另有 %@ 段接駁", option.rides.count - visible.count))
            }
        }.lineLimit(1)
    }
    private func time(_ seconds: Double, symbol: String) -> some View {
        HStack(spacing: 1) {
            Image(systemName: symbol)
            if !condensed { Text("\(max(1, Int(ceil(seconds / 60))))") }
        }.liveFont(.subheadline, weight: .semibold).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
            .accessibilityElement(children: .combine)
    }
}

/// What a better route gains, on the route itself, where its quiet label would otherwise be.
struct BetterRouteTag: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    let gain: String
    @State private var arrived = false
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.up").symbolEffect(.bounce, value: arrived)
            Text(gain).monospacedDigit()
        }.liveFont(.caption, weight: .bold).lineLimit(1).fixedSize()
            // Small letters on the accent read better dark, as on the yellow exit signs.
            .foregroundStyle(Color.black.opacity(0.88))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Color(liveHex: live.appearance.accentColor), in: Capsule())
            .transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .leading)))
            .onAppear { if !InterfaceMotion.reduced(systemReduceMotion) { arrived = true } }
    }
}
/// An outline that draws itself once around a route that has just become the better one.
private struct BetterRouteOutline: ViewModifier {
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    let active: Bool
    let corner: MapChrome.Corner
    @State private var drawn: CGFloat = 0
    func body(content: Content) -> some View {
        content.overlay {
            live.shape(corner).inset(by: 1).trim(from: 0, to: drawn)
                .stroke(Color(liveHex: live.appearance.accentColor), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .opacity(drawn > 0 ? 1 : 0).allowsHitTesting(false).accessibilityHidden(true)
        }
        .onChange(of: active, initial: true) { _, active in
            withAnimation(InterfaceMotion.reduced(systemReduceMotion) ? nil : active ? .smooth(duration: 0.8) : InterfaceMotion.content) {
                drawn = active ? 1 : 0
            }
        }
    }
}
/// One light tap and one spoken line when a better route turns up, whichever page of the panel is open.
private struct BetterRouteAlerts: ViewModifier {
    @ObservedObject var planner: JourneyPlannerModel
    func body(content: Content) -> some View {
        content
            .onChange(of: planner.better, initial: true) { _, route in
                guard let route, planner.shouldAlert(route) else { return }
                Haptics.prompt()
                UIAccessibility.post(notification: .announcement, argument: AppText.text("有更好的路線：%@", route.gain))
            }
            .task(id: planner.promoted) {
                guard let route = planner.promoted else { return }
                if planner.shouldAlert(route) {
                    Haptics.prompt()
                    UIAccessibility.post(notification: .announcement, argument: AppText.text("已換成更好的路線：%@", route.gain))
                }
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                planner.finishPromotion(route)
            }
    }
}

struct JourneyOptionsView: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    let collapse: () -> Void
    var compact = false
    var expand: () -> Void = {}
    var showSteps: () -> Void = {}
    var go: (JourneyOption) -> Void = { _ in }
    /// The trip starts across town: it is previewed or planned again from here, not set out on.
    var away = false
    var startHere: () -> Void = {}
    private var spacious: Bool { dynamicTypeSize.isAccessibilitySize || live.appearance.textScale > 1.25 }
    /// Until a route is confirmed nothing is selected and the first one fills the card: it is not listed again below.
    /// A choice whose time is known is worth more than one still to be confirmed.
    private var comparisons: [JourneyOption] {
        let shown = planner.selectedID ?? planner.featuredOptions.first?.id, now = Date()
        // The recommendation is always among them; the others in the order they already stand in.
        let lead = planner.options.first
        // A taxi all the way has its own place below the list, unless it is the recommendation.
        let others = ([lead].compactMap { $0 } + planner.shownOptions.filter { $0.id != lead?.id && !$0.taxiOnly }).filter { $0.id != shown }
        let known = others.filter { model.journeyDuration($0, at: now)?.uncertainWaits == 0 }
        return Array((known + others.filter { other in !known.contains { $0.id == other.id } }).prefix(2))
    }
    /// The route being read, open, and the ones worth weighing against it, closed, in one list whose order
    /// stays the same whichever is open.
    private var listed: [JourneyOption] {
        guard let shown = planner.selected ?? planner.featuredOptions.first else { return [] }
        let ids = Set([shown.id] + comparisons.map(\.id))
        return planner.shownOptions.filter { ids.contains($0.id) }
    }
    /// When the current search began, so a long wait can be explained instead of only spinning.
    @State private var searchStarted = Date()
    /// Late at night most lines have stopped: planning for the first morning service is one tap away.
    private func firstServiceMorning(at date: Date) -> Date? {
        guard planner.scheduledDeparture == nil, !planner.started else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Taipei")!
        let hour = calendar.component(.hour, from: date)
        guard hour >= 23 || hour < 5 else { return nil }
        let day = hour >= 23 ? calendar.date(byAdding: .day, value: 1, to: date) ?? date : date
        return calendar.date(bySettingHour: 6, minute: 0, second: 0, of: day)
    }
    var body: some View {
        TimelineView(.periodic(from: Date(timeIntervalSince1970: 0), by: 15)) { timeline in
            content(at: timeline.date)
        }
        .onChange(of: planner.planning, initial: true) { _, planning in if planning { searchStarted = Date() } }
        .onChange(of: planner.selectedID, initial: true) { _, _ in planner.retainVisiblePreview() }
        .onChange(of: compact, initial: true) { _, compact in planner.readingAll = !compact }
        .onDisappear { planner.readingAll = false }
        // Notices that name a route on these options are marked on them.
        .task(id: planner.options.count) { if !planner.options.isEmpty { await model.refreshNotices() } }
    }
    @ViewBuilder private func content(at date: Date) -> some View {
        // Before the first option arrives, placeholder rows hold the space the options will
        // fill; once some are listed, a further search shows only the small progress row.
        let awaitingFirst = planner.options.isEmpty && planner.message == nil
            && (planner.planning || model.loading || planner.checkingWalks)
        let noOptions = planner.emptyOptionsMessage != nil && !model.loading
        VStack(alignment: .leading, spacing: 0) {
            if awaitingFirst {
                LoadingRows(count: compact ? 2 : 3, label: live.text("查詢中"))
                    .accessibilityIdentifier("journey-options-loading")
            } else if planner.planning || model.loading {
                HStack(spacing: 10) { ProgressView(); Text(live.text("查詢中")).liveFont(.subheadline) }.padding(.vertical, 8)
            }
            if planner.options.isEmpty, planner.planning || planner.checkingWalks || model.loading,
               date.timeIntervalSince(searchStarted) > 20 {
                VStack(alignment: .leading, spacing: 8) {
                    Text(AppText.text("仍在查詢，網路較慢或深夜班次少時需要較久。"))
                        .liveFont(.footnote).foregroundStyle(MapChrome.secondaryText).fixedSize(horizontal: false, vertical: true)
                    Button { planner.openAppleTransit() } label: {
                        Label(AppText.text("其他交通方式"), systemImage: "arrow.up.right.square").liveFont(.subheadline, weight: .semibold).frame(minHeight: 44)
                    }.accessibilityIdentifier("journey-slow-other-transport")
                }.padding(.vertical, 6).transition(.opacity).accessibilityIdentifier("journey-slow-search")
            }
            if let message = planner.message ?? (model.loading ? nil : planner.emptyOptionsMessage) {
                if noOptions {
                    let morning = firstServiceMorning(at: date)
                    EmptyStateView(symbol: "bus", message: live.text(message) + (morning == nil ? "" : "\n" + AppText.text("深夜多數公車與捷運已收班，可改查早上的首班。"))) {
                        VStack(spacing: 8) {
                            if let morning {
                                Button { model.setJourneyDeparture(morning) } label: {
                                    Label(AppText.text("改為早上 6:00 出發"), systemImage: "sunrise").frame(minHeight: 44)
                                }.buttonStyle(.borderedProminent).tint(Color(accentFill: live.appearance.accentColor)).accessibilityIdentifier("journey-plan-first-service")
                            }
                            ViewThatFits {
                                HStack(spacing: 10) { emptyOptionActions }
                                VStack(spacing: 8) { emptyOptionActions }
                            }
                        }.liveFont(.subheadline, weight: .semibold)
                    }.accessibilityElement(children: .contain).accessibilityIdentifier("journey-empty-options-message")
                } else {
                    Text(live.text(message)).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText)
                        .accessibilityIdentifier("journey-empty-options-message")
                }
            }
            if compact, !planner.options.isEmpty {
                if spacious, let option = planner.selected ?? planner.featuredOptions.first {
                    VStack(alignment: .leading, spacing: 16) {
                        summary(option, at: date, compact: true)
                        HStack(spacing: 12) {
                            if away {
                                startHereButton(option).frame(maxWidth: .infinity)
                                previewButton(option).frame(maxWidth: .infinity)
                            } else {
                                stepsButton(option).frame(maxWidth: .infinity)
                                goButton(option).frame(maxWidth: .infinity)
                            }
                        }
                    }.padding(16).background(Color(uiColor: .tertiarySystemFill), in: live.shape(.panel))
                        .modifier(BetterRouteOutline(active: planner.promoted?.id == option.id, corner: .panel))
                } else {
                let rows = listed, open = planner.selectedID ?? rows.first?.id
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, option in
                        if option.id == open {
                            HStack(spacing: 12) { compactSummary(option, at: date); compactActions(option) }
                                .padding(.horizontal, 12).padding(.vertical, 11)
                                .background(Color(uiColor: .systemBackground).opacity(0.78), in: live.shape(.row))
                                .modifier(BetterRouteOutline(active: planner.promoted != nil, corner: .row))
                                .padding(3).transition(.opacity)
                        } else {
                            closedRow(option, at: date)
                                .overlay(alignment: .top) { if index > 0, rows[index - 1].id != open { Divider().padding(.horizontal, 15) } }
                                .transition(.opacity)
                        }
                    }
                }
                .background(Color(uiColor: .tertiarySystemFill), in: live.shape(.panel))
                .padding(.horizontal, 1)
                .animation(InterfaceMotion.reduced(systemReduceMotion) ? nil : InterfaceMotion.panel, value: open)
                .animation(InterfaceMotion.reduced(systemReduceMotion) ? nil : InterfaceMotion.panel, value: rows.map(\.id))
                }
                if spacious, !comparisons.isEmpty {
                    VStack(spacing: 8) { ForEach(comparisons) { comparison($0, at: date) } }.padding(.top, 10)
                }
                HStack(spacing: 8) {
                    Button(action: expand) {
                        HStack(spacing: 4) {
                            Text(AppText.text("全部路線"))
                            if planner.options.count > listed.count { Text("\(planner.options.count)").monospacedDigit() }
                            Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                        }.liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).frame(minHeight: 44).padding(.horizontal, 4).contentShape(Rectangle())
                    }.buttonStyle(PhonePressStyle()).accessibilityElement(children: .combine)
                        .accessibilityLabel(AppText.text("全部路線"))
                        .accessibilityValue("\(planner.options.count)")
                        .accessibilityIdentifier("journey-all-options")
                    // Return to the recommendation passed over earlier. One found since then lights up itself.
                    if planner.comparisonChanged, !planner.checkingWalks, planner.better == nil {
                        Button { planner.refreshRecommendations() } label: {
                            Label(AppText.text("查看推薦"), systemImage: "arrow.uturn.backward")
                                .liveFont(.caption, weight: .semibold).lineLimit(1).padding(.horizontal, 10).frame(minHeight: 32)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                                .frame(minHeight: 44)
                        }.buttonStyle(PhonePressStyle()).foregroundStyle(.primary)
                            .accessibilityIdentifier("journey-refresh-options")
                            .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .leading)))
                    }
                    Spacer(minLength: 4)
                    if planner.checkingWalks { comparing } else if let taxi = waitingTaxi { taxiChip(taxi, at: date) }
                }.padding(.top, 2)
                .animation(InterfaceMotion.reduced(systemReduceMotion) ? nil : InterfaceMotion.chrome,
                           value: planner.comparisonChanged && !planner.checkingWalks && planner.better == nil)
            } else {
                LazyVStack(spacing: 0) {
                    let shown = planner.shownOptions
                    ForEach(shown) { option in
                        VStack(spacing: 0) {
                            optionRow(option, at: date)
                            if option.id != shown.last?.id { Divider() }
                        }
                        // A row often gives way to the same route from a nearer stop, in the same place: the old one
                        // is gone before the new one comes, so their words never lie over each other.
                        .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.12)),
                                                removal: .opacity.animation(.easeOut(duration: 0.1))))
                    }
                }
                .animation(InterfaceMotion.reduced(systemReduceMotion) ? nil : InterfaceMotion.chrome, value: planner.shownOptions.map(\.id))
            }
            if planner.checkingWalks, !compact || planner.options.isEmpty { comparing.padding(.vertical, 8) }
            if planner.comparisonChanged, !planner.checkingWalks, !compact {
                Button { planner.refreshRecommendations() } label: {
                    Label(AppText.text("查看推薦"), systemImage: "arrow.uturn.backward").liveFont(.subheadline).frame(minHeight: 44)
                }.accessibilityIdentifier("journey-refresh-options")
            }
        }
        // The placeholder rows give way to the first routes instead of being swapped for them.
        .animation(InterfaceMotion.reduced(systemReduceMotion) ? nil : InterfaceMotion.content, value: awaitingFirst)
    }
    /// The taxi while it is not in the list itself.
    private var waitingTaxi: JourneyOption? {
        planner.options.first { $0.taxiOnly }.flatMap { taxi in listed.contains { $0.id == taxi.id } ? nil : taxi }
    }
    /// 「🚕 約 18 分 · 約 215 元」: one tap away, and never between the routes.
    private func taxiChip(_ option: JourneyOption, at date: Date) -> some View {
        let time = headline(model.journeyDuration(option, at: date)), fare = option.taxiFare(at: planner.clock(date)).map { AppText.text("約 %@ 元", String($0)) }
        let whole = [time, fare].compactMap { $0 }.joined(separator: " · ")
        func words(_ text: String) -> some View {
            HStack(spacing: 5) {
                Image(systemName: "car.fill").font(.footnote)
                Text(text).monospacedDigit()
            }.lineLimit(1).fixedSize()
        }
        return Button { if !planner.justMoved { planner.select(option) } } label: {
            ViewThatFits(in: .horizontal) { words(whole); words(time) }
                .liveFont(.footnote, weight: .semibold).padding(.horizontal, 11).frame(minHeight: 32)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(PhonePressStyle()).foregroundStyle(.primary)
            .accessibilityLabel(AppText.text("計程車") + ", " + whole)
            .accessibilityHint(AppText.text("預覽此路線"))
            .accessibilityIdentifier("journey-taxi")
            .transition(.opacity)
    }
    private var comparing: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(AppText.text(planner.options.isEmpty ? "確認接駁與其他方案" : "繼續比較其他方案"))
                .liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(spacious ? nil : 1).minimumScaleFactor(0.8)
        }.accessibilityElement(children: .combine)
            .accessibilityIdentifier("journey-comparing-alternatives")
            .transition(.opacity)
    }
    @ViewBuilder private var emptyOptionActions: some View {
        Button { planner.plan(metadata:model.metadata) } label: {
            Label(AppText.text("重新查詢"),systemImage:"arrow.clockwise").frame(minHeight:44)
        }.buttonStyle(.bordered).accessibilityIdentifier("journey-retry-search")
        Button { planner.openAppleTransit() } label: {
            Label(AppText.text("其他交通方式"), systemImage: "arrow.up.right.square").frame(minHeight:44)
        }.buttonStyle(.bordered).accessibilityIdentifier("journey-empty-other-transport")
    }
    private func usable(_ option: JourneyOption) -> Bool {
        planner.canUse(option)
    }
    /// A trip planned for later, or one whose train leaves hours from now, is started when it is time, from the same route.
    private func startable(_ option: JourneyOption) -> Bool {
        planner.scheduledDeparture == nil && usable(option) && (planner.duration(option, at: Date())?.idleSeconds ?? 0) < 5_400
    }
    /// Trips with six rides are rare, so their test has the room of four taken away instead.
    private static let chainWidth: CGFloat? = {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--test-narrow-chain") { return 150 }
        #endif
        return nil
    }()
    private func compactSummary(_ option: JourneyOption, at date: Date) -> some View {
        Button { planner.select(option); collapse() } label: {
                summary(option, at: date, compact: true).frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading).contentShape(Rectangle())
            }.buttonStyle(PhonePressStyle()).foregroundStyle(.primary)
                .accessibilityIdentifier("journey-option-" + option.id)
    }
    private func compactActions(_ option: JourneyOption) -> some View {
        VStack(spacing: 6) {
            if away {
                previewButton(option).frame(width: 66, height: 46)
                startHereButton(option).frame(width: 66, height: 64)
            } else {
                goButton(option).frame(width: 66, height: 60)
                stepsButton(option).frame(width: 66, height: 48)
            }
        }.frame(width: 66)
    }
    /// The same steps page as 步驟, as the main action.
    private func previewButton(_ option: JourneyOption) -> some View {
        Button { planner.select(option); showSteps() } label: {
            Text(AppText.text("預覽")).liveFont(.body, weight: .bold).lineLimit(1).minimumScaleFactor(0.7)
                .padding(.horizontal, 4).frame(maxWidth: .infinity, minHeight: 46)
                .foregroundStyle(.white).background(Color(accentFill: live.appearance.accentColor), in: live.shape(.row))
                .contentShape(live.shape(.row))
        }.buttonStyle(PhonePressStyle())
            .disabled(!option.verified).opacity(option.verified ? 1 : 0.42)
            .accessibilityLabel(AppText.text("預覽此路線"))
            .accessibilityIdentifier("journey-steps-" + option.id)
    }
    private func startHereButton(_ option: JourneyOption) -> some View {
        Button(action: startHere) {
            VStack(spacing: 2) {
                Image(systemName: "location.fill").liveFont(.footnote, weight: .semibold)
                Text(AppText.text("從目前\n位置出發")).liveFont(.caption, weight: .semibold)
                    .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.7)
            }.padding(.horizontal, 3)
        }.buttonStyle(MapTileStyle())
            .accessibilityLabel(AppText.text("從目前位置出發"))
            .accessibilityIdentifier("journey-start-here-" + option.id)
    }
    @ViewBuilder private func goButton(_ option: JourneyOption) -> some View {
        if option.taxiOnly {
            let call = TaxiCall(planner, option: option, index: 0)
            TaxiCallButton(call: call, date: planner.clock(Date()), ready: { !planner.justMoved }) {
                Text(call.later ? AppText.text("叫車") : taxiCallTitle).liveFont(.body, weight: .bold).minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 56)
            }.buttonStyle(MapTileStyle(prominent: true, tint: MapChrome.go))
                .disabled(!option.verified)
                .accessibilityIdentifier("journey-call-taxi")
        } else {
        Button { if !planner.justMoved { go(option) } } label: {
            Text(AppText.text("出發")).liveFont(.body, weight: .bold)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 56)
        }.buttonStyle(MapTileStyle(prominent: true, tint: MapChrome.go))
                    .disabled(!startable(option))
                    .accessibilityLabel(AppText.text("開始導航"))
                    .accessibilityIdentifier("journey-go-" + option.id)
        }
    }
    private func stepsButton(_ option: JourneyOption) -> some View {
        Button {
#if DEBUG
                    model.recordMapTap("journey-steps:" + option.id)
#endif
                    planner.select(option); showSteps()
                } label: {
                    HStack(spacing: 3) {
                        Text(AppText.text("步驟")); Image(systemName: "chevron.right")
                    }.liveFont(.caption, weight: .semibold).frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(MapActionStyle())
                    // Preview remains available when current supply prevents Go.
                    .disabled(!option.verified)
                    .accessibilityLabel(AppText.text("查看搭乘步驟"))
                    .accessibilityIdentifier("journey-steps-" + option.id)
    }
    /// Beside tonight's coach, 「約 3 小時」 for the morning's train looks like a better trip passed over: it says when it leaves.
    private func leavesLater(_ option: JourneyOption, _ timing: JourneyDuration?, at date: Date) -> String? {
        let shown = planner.selected.flatMap { model.journeyDuration($0, at: date) }
        guard let timing, timing.idleSeconds - (shown?.idleSeconds ?? 0) >= 3_600 else { return nil }
        let leave = timing.leaveBy(option.rides).map { RailClock.label($0, now: timing.referenceDate) }
        return AppText.text("最晚 %@ 出發", leave ?? timing.clockLabel(after: timing.idleSeconds))
    }
    /// What sets a route apart, unless its bicycle or its name has already said so.
    private func trait(_ option: JourneyOption) -> String? {
        planner.shownLabel(option).flatMap { ["騎 YouBike", "步行即可", "YouBike 接駁", "計程車"].contains($0) ? nil : live.text($0) }
    }
    /// A route of the list while another is open: how long, by what, and the one thing that sets it apart. A tap opens it here.
    private func closedRow(_ option: JourneyOption, at date: Date) -> some View {
        let timing = model.journeyDuration(option, at: date)
        // In Chinese a line is known by its name (文湖線), not its code; English signs lead with the code.
        let routes = option.rides.map(\.route.chainName).joined(separator: " → ")
        let name = routes.isEmpty ? AppText.text(option.taxiOnly ? "計程車" : option.cycles ? "騎 YouBike" : "步行即可") : routes
        let better = planner.better.flatMap { $0.id == option.id ? $0 : nil }, later = leavesLater(option, timing, at: date)
        let remark = later ?? trait(option), fare = model.fareLabel(option)
        return Button { if !planner.justMoved { planner.select(option) } } label: {
            HStack(spacing: 8) {
                Text(headline(timing)).liveFont(.subheadline, weight: .semibold).monospacedDigit().lineLimit(1).fixedSize()
                    .frame(minWidth: 82, alignment: .leading)
                if option.cycles { Image(systemName: "bicycle").liveFont(.footnote) }
                if option.hailed { Image(systemName: "car.fill").liveFont(.footnote) }
                // What does not fit goes whole, the fare first: 「車資 2…」 says nothing.
                ViewThatFits(in: .horizontal) {
                    closedFacts(name, better: better, remarks: [remark, fare].compactMap { $0 }, whole: true)
                    closedFacts(name, better: better, remarks: [remark ?? fare].compactMap { $0 }, whole: true)
                    closedFacts(name, better: better, remarks: [later].compactMap { $0 }, whole: false)
                }
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(MapChrome.secondaryText)
            }
            .padding(.horizontal, 15).frame(maxWidth: .infinity, minHeight: 46).contentShape(Rectangle())
        }.buttonStyle(PhonePressStyle()).foregroundStyle(.primary)
            .modifier(BetterRouteOutline(active: better != nil, corner: .row))
            .smoothChanges(planner.better)
            .accessibilityElement(children: .combine)
            .accessibilityHint(AppText.text("預覽此路線"))
            .accessibilityIdentifier("journey-compare-" + option.id)
    }
    private func closedFacts(_ name: String, better: JourneyPlannerModel.BetterRoute?, remarks: [String], whole: Bool) -> some View {
        HStack(spacing: 6) {
            Text(name).lineLimit(1).fixedSize(horizontal: whole, vertical: false)
            Spacer(minLength: 0)
            if let better { BetterRouteTag(gain: better.gain) }
            if !remarks.isEmpty, better == nil || !whole || remarks.count == 1 {
                Text(remarks.joined(separator: " · ")).foregroundStyle(MapChrome.secondaryText).monospacedDigit().lineLimit(1).fixedSize()
            }
        }.liveFont(.footnote)
    }
    private func comparison(_ option: JourneyOption, at date: Date) -> some View {
        let timing = model.journeyDuration(option, at: date)
        // In Chinese a line is known by its name (文湖線), not its code; English signs lead with the code.
        let routes = option.rides.map(\.route.chainName).joined(separator: " → ")
        let better = planner.better.flatMap { $0.id == option.id ? $0 : nil }
        // The duration keeps one line ("約 46 分鐘", not "約 46／分鐘"); the fare gives way first.
        let duration = Text(headline(timing)).liveFont(.subheadline, weight: .semibold).monospacedDigit()
            .lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
        let name = Text(routes.isEmpty ? AppText.text(option.taxiOnly ? "計程車" : option.cycles ? "騎 YouBike" : "步行即可") : routes)
        let later = leavesLater(option, timing, at: date)
        let usual = VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                duration
                Spacer(minLength: 0)
                if let fare = model.fareLabel(option) {
                    // Whole or not at all: 「車資 2…」 says nothing.
                    ViewThatFits(in: .horizontal) {
                        Text(fare).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).monospacedDigit().lineLimit(1).fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
                Image(systemName: "chevron.right").liveFont(.caption2).foregroundStyle(MapChrome.secondaryText)
            }
            HStack(spacing: 4) {
                if option.cycles { Image(systemName: "bicycle") }
                if option.hailed { Image(systemName: "car.fill") }
                name
                if let better { BetterRouteTag(gain: better.gain).layoutPriority(1) }
                // The bicycle and the name already say 「騎 YouBike」 or 「步行即可」; the line has no room to say it twice.
                else if let label = trait(option) { Text(label).foregroundStyle(MapChrome.secondaryText) }
            }.liveFont(.footnote).lineLimit(spacious ? nil : 1)
            if let later { Text(later).liveFont(.footnote, weight: .semibold).monospacedDigit().lineLimit(spacious ? nil : 1).minimumScaleFactor(0.8) }
        }
        return Button { planner.select(option) } label: {
            usual.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Color(uiColor: .tertiarySystemFill).opacity(0.7), in: live.shape(.row))
                .modifier(BetterRouteOutline(active: planner.better?.id == option.id, corner: .row))
                .contentShape(live.shape(.row))
        }.buttonStyle(PhonePressStyle()).foregroundStyle(.primary)
            .smoothChanges(planner.better)
            .accessibilityElement(children: .combine)
            .accessibilityHint(AppText.text("預覽此路線"))
            .accessibilityIdentifier("journey-compare-" + option.id)
    }
    private func optionRow(_ option: JourneyOption, at date: Date) -> some View {
        Button { if !planner.justMoved { planner.select(option); collapse() } } label: {
            HStack(spacing: 12) {
                summary(option, at: date, compact: false).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: option.id == planner.selectedID ? "checkmark.circle.fill" : "chevron.right")
                    .foregroundStyle(option.id == planner.selectedID ? Color(accentInk: live.appearance.accentColor) : Color.secondary)
                    .symbolSwap(option.id == planner.selectedID)
            }.padding(.vertical, 14).contentShape(Rectangle())
        }.buttonStyle(RowPressStyle()).foregroundStyle(.primary)
            .accessibilityIdentifier("journey-option-" + option.id)
            .accessibilityHint(AppText.text("預覽此路線"))
    }
    /// With a wait still open the total is not known, but the way itself is: 「行程約 35 分」 says more than 「時間待確認」.
    private func headline(_ timing: JourneyDuration?) -> String {
        timing.map { $0.unknownWaits > 0 && $0.travelSeconds > 0 ? $0.label : $0.conciseLabel } ?? AppText.text("確認接駁中")
    }
    private func summary(_ option: JourneyOption, at date: Date, compact: Bool) -> some View {
        let timing = model.journeyDuration(option, at: date)
        let promoted = planner.promoted.flatMap { $0.id == option.id ? $0 : nil }
        let news = promoted ?? planner.better.flatMap { $0.id == option.id ? $0 : nil }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(headline(timing))
                    .liveFont(compact ? .title2 : .title3, weight: .bold, design: .rounded)
                    // Beside a wide tag it gets a little smaller rather than dropping its last word to a second line.
                    .monospacedDigit().lineLimit(spacious ? nil : 1).minimumScaleFactor(0.75)
                    .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                    .accessibilityIdentifier("journey-preview-duration-" + option.id)
                    .liveNumericText(headline(timing), countsDown: true)
                if let news {
                    BetterRouteTag(gain: news.gain)
                } else if let label = planner.shownLabel(option) {
                    Text(live.text(label)).liveFont(.caption2, weight: .semibold).foregroundStyle(MapChrome.secondaryText)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            // One line: when you get there and what it costs. The wait is already inside the time above,
            // is broken down behind the steps' ⓘ, and is still read out with VoiceOver.
            let facts = [timing.map { $0.unknownWaits > 0 ? $0.waitingLabel : $0.expectedArrivalLabel }, timing?.timeZoneNote(), model.fareLabel(option)].compactMap { $0 }
            if !facts.isEmpty {
                Text(facts.joined(separator: " · ")).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
                    .liveNumericText(facts.first).lineLimit(spacious ? nil : 1).minimumScaleFactor(0.8)
                    .accessibilityLabel((facts + (option.walkingOnly ? [] : [timing?.expectedWaitingLabel].compactMap { $0 })).joined(separator: ", "))
                    .accessibilityIdentifier("journey-facts-" + option.id)
            }
            TrainSummaryLine(option: option, duration: timing, started: planner.started)
            if let warning = model.noticeWarning(option) {
                Label(AppText.text("公告提到 %@：%@", warning.route, warning.notice.title), systemImage: "exclamationmark.triangle.fill")
                    .liveFont(.footnote).foregroundStyle(MapChrome.caution).lineLimit(spacious ? nil : compact ? 1 : 2)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .accessibilityIdentifier("journey-notice-" + option.id)
            }
            Group {
                if compact {
                    // A carousel page has a fixed height: a chain that wrapped onto a second line pushed the
                    // page's first line (the travel time) out of view. Keep it to one line, dropping the
                    // walking minutes when the whole chain does not fit; the steps still list them.
                    ViewThatFits(in: .horizontal) {
                        JourneyRouteChain(option: option).fixedSize(horizontal: true, vertical: false)
                        JourneyRouteChain(option: option, condensed: true).fixedSize(horizontal: true, vertical: false)
                        JourneyRouteChain(option: option, condensed: true, codes: true).fixedSize(horizontal: true, vertical: false)
                        if !option.rides.isEmpty {
                            JourneyRouteChain(option: option, ridesOnly: true, codes: true).fixedSize(horizontal: true, vertical: false)
                            JourneyRouteChain(option: option, ridesOnly: true, codes: true, signsOnly: true).fixedSize(horizontal: true, vertical: false)
                            // Too many rides for one line even then: the long ones by name, the others as a count.
                            ForEach(Array((1..<max(2, option.rides.count)).reversed()), id: \.self) { count in
                                JourneyRouteChain(option: option, ridesOnly: true, codes: true, signsOnly: true, shown: count).fixedSize(horizontal: true, vertical: false)
                            }
                        } else { JourneyRouteChain(option: option, codes: true) }
                    }.frame(maxWidth: Self.chainWidth, alignment: .leading)
                } else {
                    ViewThatFits(in: .horizontal) {
                        JourneyRouteChain(option: option).fixedSize(horizontal: true, vertical: false)
                        JourneyRouteChain(option: option, codes: true)
                    }
                }
            }.padding(.top, 5)
            // A carousel page has room for one remark; a disruption matters more than the trade-off.
            if promoted != nil, !compact || spacious || model.noticeWarning(option) == nil {
                Text(AppText.text("已換成更好的路線")).liveFont(.footnote, weight: .semibold)
                    .foregroundStyle(Color(accentInk: live.appearance.accentColor)).lineLimit(spacious ? nil : 1).minimumScaleFactor(0.85)
                    .transition(.opacity)
            } else if let reason = planner.optionReasons[option.id], !compact || spacious || (model.noticeWarning(option) == nil && option.trip?.trainFamily == nil) {
                Text(reason).liveFont(.footnote).foregroundStyle(MapChrome.secondaryText).lineLimit(spacious ? nil : 1).minimumScaleFactor(0.85)
                    .accessibilityIdentifier("journey-recommendation-reason")
            }
            if live.language == .english, let first = option.rides.first, let last = option.rides.last {
                Text(first.boarding.name + " → " + last.alighting.name).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(spacious ? nil : 1)
            }
            if let unavailable = planner.unavailableBoarding(option) {
                Text(unavailable.route + " · " + (unavailable.status == JourneyPlannerModel.missedTrainStatus ? AppText.text("來不及搭了") : EstimateFeed.label(unavailable.status))).liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
            }
        }
    }
}

private struct JourneySavedShortcuts: View {
    @ObservedObject var model: TransitAppModel
    @ObservedObject private var library: CommuteLibrary
    let choose: (SavedJourney) -> Void
    init(model: TransitAppModel, choose: @escaping (SavedJourney) -> Void) {
        self.model = model; library = model.commutes; self.choose = choose
    }
    var body: some View {
        if !library.journeys.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(AppText.text("常用行程")).liveFont(.subheadline, weight: .semibold)
                ForEach(library.journeys.prefix(3)) { saved in
                    Button { choose(saved) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: saved.symbol).foregroundStyle(MapChrome.secondaryText).frame(width: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(saved.title).liveFont(.body, weight: .medium)
                                Text((saved.origin?.localizedName ?? AppText.text("目前位置")) + " → " + saved.destination.localizedName)
                                    .liveFont(.caption).foregroundStyle(MapChrome.secondaryText).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                        }.frame(minHeight: 52).contentShape(Rectangle())
                    }.buttonStyle(PhonePressStyle()).foregroundStyle(.primary)
                        .accessibilityIdentifier("journey-saved-" + saved.id.uuidString)
                        .accessibilityHint(AppText.text("預覽此路線"))
                }
            }.padding(.vertical, 8)
        }
    }
}

private struct JourneyArrivalTime: View {
    let duration: JourneyDuration
    var body: some View {
        Text(duration.expectedArrivalLabel + (duration.timeZoneNote().map { " · " + $0 } ?? ""))
            .liveNumericText(duration.expectedArrivalLabel)
            .liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct JourneyTimingExplanation: View {
    let duration: JourneyDuration
    let close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Text(AppText.text("行程時間說明")).liveFont(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(action: close) { CloseGlyph() }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AppText.text("關閉時間說明")).accessibilityIdentifier("journey-time-close")
            }.padding(.horizontal, 20).padding(.top, 12)
            // As tall as what it says; it scrolls only where that is more than fits.
            ViewThatFits(in: .vertical) { breakdown; ScrollView { breakdown } }
        }.frame(idealWidth: 320, maxWidth: 420, maxHeight: 600)
    }
    private func symbol(_ kind: JourneyDuration.Component.Kind) -> String {
        switch kind {
        case .walking: return "figure.walk"
        case .station: return "figure.stairs"
        case .waiting: return "clock"
        case .transit: return "tram.fill"
        case .cycling: return "bicycle"
        case .handling: return "parkingsign"
        case .hailing: return "hourglass"
        case .driving: return "car.fill"
        }
    }
    private var breakdown: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(duration.components) { component in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: symbol(component.kind)).foregroundStyle(MapChrome.secondaryText).frame(width: 24)
                    Text(component.title).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text(component.durationLabel).monospacedDigit().fixedSize()
                }.accessibilityElement(children: .combine)
                    .accessibilityIdentifier("journey-time-component-" + component.kind.rawValue)
            }
            Divider()
            if duration.idleSeconds >= 60 {
                Text(AppText.text("從最晚 %@ 出發起算", duration.clockLabel(after: duration.idleSeconds))).fixedSize(horizontal: false, vertical: true)
            }
            if !duration.waits.isEmpty { Text(duration.waitingLabel) }
            Text(duration.arrivalLabel)
            if let note = duration.timeZoneNote() { Text(note).foregroundStyle(MapChrome.secondaryText) }
            if duration.ridingSeconds > 0 { Text(duration.ridingSourceLabel).foregroundStyle(MapChrome.secondaryText) }
            if !duration.waits.isEmpty {
                Text(AppText.text("總時間已包含步行、候車、進出站及取還車；不需另外相加。"))
                    .foregroundStyle(MapChrome.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
        }.liveFont(.subheadline).padding(20)
    }
}

struct JourneyItineraryView: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    var showMap: () -> Void = {}
    @State private var showTimingInfo = false
    /// When to set out: for a train two minutes early, else now or as late as the first service allows.
    private func leaveClock(_ duration: JourneyDuration, _ option: JourneyOption) -> String {
        duration.leaveBy(option.rides).map { RailClock.label($0, now: duration.referenceDate) } ?? duration.clockLabel(after: duration.idleSeconds)
    }
    var body: some View {
        if let option = planner.selected {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    // How long is the headline; the place itself ends the line below.
                    Text(AppText.text("往 %@", planner.destination?.localizedName ?? AppText.text("目的地")))
                        .liveFont(.subheadline, weight: .medium).foregroundStyle(MapChrome.secondaryText).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("journey-destination-title")
                    TimelineView(.periodic(from: Date(timeIntervalSince1970: 0), by: 15)) { timeline in
                        if let duration = model.journeyDuration(option, at: timeline.date) {
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(planner.started ? duration.summaryLabel(remaining: true) : duration.conciseLabel)
                                        .liveFont(.title2, weight: .bold, design: .rounded).monospacedDigit().liveNumericText(duration.conciseLabel, countsDown: true)
                                    JourneyArrivalTime(duration: duration)
                                }.accessibilityElement(children: .combine).accessibilityIdentifier("journey-duration-breakdown")
                                Spacer()
                                Button { showTimingInfo = true } label: { Image(systemName: "info.circle").frame(width: 48, height: 48) }
                                    .accessibilityLabel(AppText.text("行程時間說明")).accessibilityIdentifier("journey-time-info")
                                    .popover(isPresented: $showTimingInfo) {
                                        JourneyTimingExplanation(duration: duration) { showTimingInfo = false }
                                            .environment(\.dynamicTypeSize, dynamicTypeSize)
                                            .presentationCompactAdaptation(.popover)
                                    }
                            }
                        }
                    }
                }.padding(.bottom, 18)
                TimelineView(.periodic(from: .now, by: 15)) { timeline in
                    // Under way the live rows say it better, so a trip in progress shows no clocks.
                    let duration = planner.started ? nil : model.journeyDuration(option, at: timeline.date)
                    VStack(alignment: .leading, spacing: 0) {
                        TripStop(name: planner.origin?.localizedName ?? AppText.text("目前位置"), chinese: planner.origin?.name,
                                 clock: duration.map { leaveClock($0, option) },
                                 mark: .start(located: planner.usingLocation), above: .none, below: .walk)
                        ForEach(option.walks.indices, id: \.self) { index in
                            if option.walks[index].bike != nil {
                                JourneyCyclingStep(model: model, planner: planner, option: option, index: index, showMap: showMap)
                            } else {
                                JourneyWalkingStep(model: model, planner: planner, option: option, index: index, showMap: showMap)
                            }
                            if option.rides.indices.contains(index) {
                                JourneyRideStep(model: model, planner: planner, option: option, index: index, showMap: showMap)
                            }
                        }
                        TripStop(name: planner.destination?.localizedName ?? AppText.text("目的地"), chinese: planner.destination?.name,
                                 clock: duration.flatMap { $0.unknownWaits > 0 ? nil : AppText.text("約 %@", $0.clockLabel(after: $0.totalSeconds)) },
                                 mark: .end, above: .walk, below: .none,
                                 spoken: AppText.text("抵達") + " " + (planner.destination?.localizedName ?? AppText.text("目的地")))
                    }
                }
            }
        }
    }
}

/// A place on the line, once: where one stretch ends and the next begins, with its time on the right.
private struct TripStop: View {
    @Environment(\.liveSettings) private var live
    enum Mark { case start(located: Bool), board(Color), alight(Color), end }
    let name: String
    var chinese: String? = nil
    var clock: String? = nil
    let mark: Mark
    let above: TripRail
    let below: TripRail
    var spoken: String? = nil
    var faded = false
    private var isEnd: Bool { switch mark { case .start, .end: return true; default: return false } }
    @ViewBuilder private var symbol: some View {
        switch mark {
        case .start(let located): Image(systemName: located ? "location.circle.fill" : "mappin.circle.fill").liveFont(.title2).foregroundStyle(.blue)
        case .end: Image(systemName: "mappin.circle.fill").liveFont(.title2).foregroundStyle(.red)
        case .board(let tint): Circle().strokeBorder(tint, lineWidth: 4).frame(width: 18, height: 18)
        case .alight(let tint): Circle().fill(tint).frame(width: 18, height: 18)
        }
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(name).liveFont(.body, weight: .semibold).fixedSize(horizontal: false, vertical: true)
                if live.language == .english, let chinese, chinese != name { Text(chinese).liveFont(.caption).foregroundStyle(MapChrome.secondaryText) }
            }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine).accessibilityLabel(spoken ?? [name, live.language == .english ? chinese : nil].compactMap { $0 }.joined(separator: ", "))
            if let clock { Text(clock).liveFont(.subheadline, weight: isEnd ? .semibold : .regular).foregroundStyle(isEnd ? Color.primary : MapChrome.secondaryText).monospacedDigit().fixedSize().liveNumericText(clock) }
        }
        .accessibilityElement(children: .combine)
        .padding(.leading, TripRail.width + TripRail.gap).padding(.vertical, 8).frame(minHeight: 40)
        .background(alignment: .leading) {
            VStack(spacing: 0) { above.line.frame(maxHeight: .infinity); symbol; below.line.frame(maxHeight: .infinity) }
                .frame(width: TripRail.width).accessibilityHidden(true)
        }
        .opacity(faded ? 0.5 : 1)
    }
}

private struct JourneyWalkingStep: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    let option: JourneyOption
    let index: Int
    let showMap: () -> Void
    private var leg: WalkingLeg { option.walks[index] }
    private var walked: Bool { planner.started && ((planner.steps.firstIndex(of: .walk(index)) ?? .max) < planner.stepIndex || planner.leftCar == index) }
    private var target: String { option.rides.indices.contains(index) ? option.rides[index].boarding.localizedName : planner.destination?.localizedName ?? AppText.text("目的地") }
    private var distance: String? { leg.distance.flatMap { $0 >= 50 ? distanceLabel($0) : nil } }
    private var shown: String {
        if walked { return leg.drives ? AppText.text("已到 %@", target) : AppText.text("已走到 ") + target }
        if leg.internalTransfer { return AppText.text("站內轉乘 · %@", leg.shortTimeLabel) }
        return [leg.timeLabel, leg.drives ? fare : distance].compactMap { $0 }.joined(separator: " · ")
    }
    private var fare: String? {
        let fare = leg.taxiFare(at: planner.clock(Date()))
        return fare.published ? AppText.text("約 %@ 元", String(fare.amount)) : nil
    }
    private var spoken: String {
        if walked { return leg.drives ? AppText.text("已到 %@", target) : AppText.text("已走到 ") + target }
        let what = leg.internalTransfer ? AppText.text("站內轉乘 · %@", target) : (leg.drives ? AppText.text("開車或搭計程車至 ") : AppText.text("步行至 ")) + target
        return [what, distance, leg.timeLabel].compactMap { $0 }.joined(separator: ", ")
    }
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: walked ? "checkmark.circle.fill" : leg.internalTransfer ? "arrow.triangle.swap" : leg.drives ? "car.fill" : "figure.walk").liveFont(.body, weight: .semibold)
                .foregroundStyle(walked ? MapChrome.positive : MapChrome.secondaryText).frame(width: 24)
                .symbolSwap(walked)
            VStack(alignment: .leading, spacing: 5) {
                // Where it leads is the next place on the line; here stands only how long and how far.
                ChipFlow(spacing: 8) {
                    Text(shown).liveFont(.subheadline, weight: .medium).foregroundStyle(MapChrome.secondaryText).monospacedDigit().padding(.vertical, 2)
                        .accessibilityLabel(spoken).accessibilityIdentifier("journey-walk-status-\(index)")
                    // The way in or out of the station is its yellow exit sign, not a third line of text.
                    if !walked, let access = leg.stationAccess, access.named { ExitSign(access: access) }
                }
                if !walked {
                    if let access = leg.stationAccess, !access.named {
                        Text(access.text).liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                    }
                    if leg.drives, !option.hailed { Text(AppText.text("這段沒有合適的大眾運輸，可開車或搭計程車")).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).fixedSize(horizontal: false, vertical: true) }
                }
            }
            Spacer(minLength: 0)
            // Of a trip by taxi the call stands at the bottom; here are the other companies, once that button names one.
            let named = option.taxiOnly && !planner.started && planner.scheduledDeparture == nil && !model.tripStartsElsewhere
            if !walked, leg.drives, !named || TaxiCall.usual != nil || TaxiCall.uberInstalled {
                TaxiCallButton(call: TaxiCall(planner, option: option, index: index), date: planner.clock(Date()), choices: true) {
                    Text(named ? AppText.text("其他方式") : AppText.text("叫車")).liveFont(.subheadline, weight: .semibold).lineLimit(1).fixedSize()
                        .padding(.horizontal, 14).frame(minHeight: 44)
                }.buttonStyle(MapActionStyle()).accessibilityIdentifier("journey-drive-\(index)")
            } else if !walked, !leg.drives, !leg.internalTransfer, planner.currentStep == .walk(index) {
                Button { model.showWalkOnMap(index); showMap() } label: {
                    Image(systemName: "arrow.triangle.turn.up.right.diamond").liveFont(.title3).frame(width: 44, height: 44)
                }.accessibilityLabel(planner.started ? AppText.text("步行導航到%@", target) : AppText.text("預覽步行至%@", target))
                    .accessibilityIdentifier("journey-in-app-walk-\(index)")
            }
        }.padding(.vertical, 8).frame(minHeight: 44).alongRail(.walk)
    }
}

/// One leg ridden on a YouBike: where to pick the bike up, how far it is ridden, and where it
/// has to be returned. The counts are what the stations reported when the trip was planned;
/// a station that has since run out is called out by `BikeStationAlert`.
private struct JourneyCyclingStep: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    let option: JourneyOption
    let index: Int
    let showMap: () -> Void
    private var leg: WalkingLeg { option.walks[index] }
    private var done: Bool { planner.started && (planner.steps.firstIndex(of: .walk(index)) ?? .max) < planner.stepIndex }
    private var target: String {
        option.rides.indices.contains(index) ? option.rides[index].boarding.localizedName
            : planner.destination?.localizedName ?? AppText.text("目的地")
    }
    var body: some View {
        if let bike = leg.bike, !done {
            VStack(alignment: .leading, spacing: 0) {
                foot(bike.toPickupSeconds, bike.toPickupMeters)
                BikeStationStop(model: model, station: bike.pickup, returning: false, index: index)
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "bicycle").liveFont(.body, weight: .semibold).foregroundStyle(MapChrome.positive).frame(minWidth: 24)
                    Text([leg.timeLabel, distanceLabel(bike.rideMeters)].joined(separator: " · "))
                        .liveFont(.subheadline, weight: .medium).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
                        .accessibilityLabel(AppText.text("騎 YouBike 至 ") + target + ", " + leg.timeLabel + ", " + distanceLabel(bike.rideMeters))
                        .accessibilityIdentifier("journey-bike-status-\(index)")
                    Spacer(minLength: 0)
                    if planner.currentStep == .walk(index) {
                        Button { model.showWalkOnMap(index); showMap() } label: {
                            Image(systemName: "arrow.triangle.turn.up.right.diamond").liveFont(.title3).frame(width: 44, height: 44)
                        }.accessibilityLabel(AppText.text("在地圖查看騎乘路線"))
                            .accessibilityIdentifier("journey-in-app-bike-\(index)")
                    }
                }.padding(.vertical, 6).frame(minHeight: 44).alongRail(.ride(MapChrome.positive))
                BikeStationStop(model: model, station: bike.dropoff, returning: true, index: index)
                foot(bike.fromDropoffSeconds, bike.fromDropoffMeters, access: leg.stationAccess)
                if planner.bikeAlert != nil { BikeStationAlert(model: model, planner: planner).padding(.vertical, 6).alongRail(.walk) }
            }
        } else {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "checkmark.circle.fill").liveFont(.body, weight: .semibold).foregroundStyle(MapChrome.positive).frame(minWidth: 24)
                Text(AppText.text("已騎到 ") + target).liveFont(.subheadline, weight: .medium).foregroundStyle(MapChrome.secondaryText)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("journey-bike-status-\(index)")
            }.padding(.vertical, 8).frame(minHeight: 44).alongRail(.walk)
        }
    }
    /// The walk to the bike and away from it. A station at the door needs no line of its own.
    @ViewBuilder private func foot(_ seconds: Double, _ meters: Double, access: StationAccess? = nil) -> some View {
        if seconds >= 30 || access != nil {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "figure.walk").liveFont(.body, weight: .semibold).foregroundStyle(MapChrome.secondaryText).frame(minWidth: 24)
                ChipFlow(spacing: 8) {
                    if seconds >= 30 {
                        Text([AppText.text("步行 %@ 分", Int(ceil(seconds / 60))), meters >= 50 ? distanceLabel(meters) : nil].compactMap { $0 }.joined(separator: " · "))
                            .liveFont(.subheadline, weight: .medium).foregroundStyle(MapChrome.secondaryText).monospacedDigit().padding(.vertical, 2)
                    }
                    if let access {
                        Group {
                            if access.named { ExitSign(access: access) }
                            else { Text(access.text).liveFont(.caption).foregroundStyle(MapChrome.secondaryText) }
                        }.accessibilityIdentifier("journey-bike-station-access-\(index)")
                    }
                }
            }.padding(.vertical, 6).frame(minHeight: 40).alongRail(.walk)
        } else { Color.clear.frame(height: 10).alongRail(.walk) }
    }
}

/// Counts move while the rider is on the way. When the station they are heading to can no
/// longer serve them, say so and offer the nearest one that can, without replanning the trip.
struct BikeStationAlert: View {
    @Environment(\.liveSettings) private var live
    /// Observed so the warning appears and clears as new counts arrive; the planner holds the
    /// same counts but does not publish them.
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    var body: some View {
        // Tap when the station the rider is heading to stops being usable, not when an
        // existing alert is shown again.
        content.smoothChanges(planner.bikeAlert?.station.id).sensoryFeedback(.warning, trigger: planner.bikeAlert?.station.id) { _, new in new != nil }
    }
    @ViewBuilder private var content: some View {
        if let alert = planner.bikeAlert {
            let renting = alert.renting, station = alert.station, replacement = alert.replacement
            VStack(alignment: .leading, spacing: 6) {
                Label(renting ? AppText.text("%@ 目前沒有車", station.localizedName)
                              : AppText.text("%@ 目前沒有空位", station.localizedName),
                      systemImage: "exclamationmark.triangle.fill")
                    .liveFont(.caption, weight: .semibold).foregroundStyle(MapChrome.caution)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("journey-bike-alert")
                if let replacement {
                    Button { planner.moveBikeStation(to: replacement, renting: renting) } label: {
                        Label(renting ? AppText.text("改到 %@ 借車", replacement.localizedName)
                                      : AppText.text("改到 %@ 還車", replacement.localizedName),
                              systemImage: "arrow.triangle.swap")
                            .liveFont(.caption, weight: .semibold).lineLimit(2)
                            .padding(.horizontal, 12).frame(minHeight: 44)
                    }.buttonStyle(MapActionStyle()).accessibilityIdentifier("journey-bike-switch")
                    .disabled(planner.changingBikeStation)
                    if planner.changingBikeStation { ProgressView().accessibilityLabel(AppText.text("正在確認新站點路線")) }
                    if let message = planner.bikeStationUpdateMessage {
                        Text(AppText.text(message)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                    }
                } else {
                    Text(live.text("附近暫時沒有可替代的站點，可重新規劃行程。"))
                        .liveFont(.caption).foregroundStyle(MapChrome.secondaryText).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct JourneyRideStep: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    let option: JourneyOption
    let index: Int
    let showMap: () -> Void
    private var ride: TransitRide { option.rides[index] }
    private var aboard: Bool { planner.started && planner.currentStep == .ride(index) }
    private var ridden: Bool { planner.started && (planner.steps.firstIndex(of: .ride(index)) ?? .max) < planner.stepIndex }
    private var tint: Color { RouteTint.accent(for: ride.route.name) }
    private var ink: Color { RouteTint.ink(for: ride.route.name) }
    /// When this ride is boarded and left, on the same clock as the arrival at the top of the page.
    /// Under way, the live rows above say it better, so a trip in progress shows none.
    private func times(at date: Date) -> (board: String, alight: String)? {
        guard !planner.started, let duration = model.journeyDuration(option, at: date) else { return nil }
        if let run = ride.train { return (RailClock.label(run.departure, now: duration.referenceDate), RailClock.label(run.arrival, now: duration.referenceDate)) }
        let riding = planner.ridingEstimates(option, at: duration.referenceDate).map(\.seconds)
        guard let times = duration.rideTimes(walking: option.walks.map { $0.duration ?? 0 }, riding: riding), times.indices.contains(index) else { return nil }
        return (duration.clockLabel(after: times[index].board), duration.clockLabel(after: times[index].alight))
    }
    /// When the rider gets to this ride's stop, before any wait there.
    private func reachesStop(at date: Date) -> Date? {
        guard !planner.started, let duration = model.journeyDuration(option, at: date), duration.waits.indices.contains(index),
              let times = duration.rideTimes(walking: option.walks.map { $0.duration ?? 0 }, riding: planner.ridingEstimates(option, at: duration.referenceDate).map(\.seconds)),
              times.indices.contains(index) else { return nil }
        return duration.referenceDate.addingTimeInterval(max(0, times[index].board - duration.waits[index].seconds))
    }
    /// How long the rider will wait once they are there. What is pulling in now is worth telling only to
    /// someone who could be on it: with ten minutes left to walk, 「進站中」 was about a train long gone.
    private func waitOnArrival(_ duration: JourneyDuration?) -> String? {
        guard let duration, duration.waits.indices.contains(index) else { return nil }
        let wait = duration.waits[index]
        if wait.evidence == .unknown || (wait.evidence == .official && !wait.missedNext) { return nil }
        let first = !planner.started ? index == 0 : planner.currentStep == .walk(index)
        if first, !wait.missedNext, let walk = option.walks[index].duration, walk <= 120 { return nil }
        return wait.expectedLabel
    }
    var body: some View {
        let rail = TripRail.ride(ridden ? tint.opacity(0.45) : tint)
        TimelineView(.periodic(from: .now, by: 15)) { timeline in
        let clock = times(at: timeline.date), exact = ride.train != nil
        VStack(alignment: .leading, spacing: 0) {
            TripStop(name: ride.boarding.localizedName, chinese: ride.boarding.name, clock: clock.map { exact ? $0.board : AppText.text("約 %@", $0.board) },
                     mark: .board(tint), above: .walk, below: rail, faded: ridden)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: ride.route.mode.symbol).liveFont(.subheadline, weight: .semibold).foregroundStyle(ink).accessibilityHidden(true)
                    RouteBadge(name: ride.route.localizedName, tintName: ride.route.name, compact: true)
                        // A ride already taken steps back; the one under way gets a soft ring.
                        .opacity(ridden ? 0.45 : 1)
                        .attentionPulse(aboard, color: tint, cornerRadius: live.radius(.badgeCompact))
                        .smoothChanges(ridden)
                        .accessibilityLabel(ride.route.mode == .bus ? AppText.text("搭乘 %@ 公車", ride.route.localizedName) : AppText.text("搭乘 %@", ride.route.localizedName))
                    Text(ride.route.towardLabel(direction: ride.direction)).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).lineLimit(2)
                    Spacer(minLength: 0)
                    if ride.train == nil { Button {
                        model.selectRoute(ride.route, direction: ride.direction, variantOnly: true, boardingStopID: ride.boarding.id); showMap()
                    } label: {
                        Text(model.metadata.isTimetabled(ride.route) ? AppText.text("看路線") : ride.route.mode == .bus ? AppText.text("看公車") : AppText.text(ride.route.id.hasPrefix("metro:TRTC") ? "看列車" : "看路線")).liveFont(.subheadline, weight: .semibold).foregroundStyle(ink).lineLimit(1).fixedSize()
                            .padding(.horizontal, 12).frame(minHeight: 34).background(tint.opacity(0.14), in: Capsule())
                            .frame(minHeight: 44)
                    }.buttonStyle(PhonePressStyle()) }
                }
                if aboard {
                    Text(AppText.text("搭乘中") + (model.onboardPlate(for: ride).map { " · " + $0 } ?? ""))
                        .liveFont(.subheadline).accessibilityIdentifier("journey-ride-status-\(index)")
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in OnboardSummary(model: model, ride: ride, date: timeline.date) }
                } else if ridden {
                    Text(AppText.text("已下車")).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).accessibilityIdentifier("journey-ride-status-\(index)")
                } else if let run = ride.train {
                    TrainChoices(planner: planner, option: option, ride: ride)
                    TrainFacts(run: run, delay: model.planner.scheduledDeparture == nil ? model.delay(of: run) : nil)
                } else {
                    TimelineView(.periodic(from: .now, by: 15)) { timeline in
                        VStack(alignment: .leading, spacing: 5) {
                            let duration = planner.duration(option, at: timeline.date)
                            // 「末班已過」 is about tonight, not about a trip that sets out in the morning.
                            if (duration?.idleSeconds ?? 0) < TripRanking.longWait {
                                JourneyArrivalView(model: model, ride: ride, walk: option.walks[index], wait: waitOnArrival(duration))
                                // Minutes only for the first bus, setting out now: when the rider changes buses is a guess.
                                if ride.route.mode == .bus {
                                    if index == 0, planner.scheduledDeparture == nil, !planner.started, let walk = option.walks[0].duration {
                                        CompanionBusRow(model: model, planner: planner, ride: ride, reach: walk, date: timeline.date)
                                    } else {
                                        CompanionBusRow(model: model, planner: planner, ride: ride, now: false, date: reachesStop(at: timeline.date) ?? planner.clock(timeline.date))
                                    }
                                }
                            }
                        }
                    }
                }
                let estimate = model.plannedRideTime(ride, at: timeline.date)
                let minutes = max(1, Int(ceil(estimate.seconds / 60)))
                Text(AppText.stops(ride.stopCount) + " · " + (exact ? AppText.minutes(minutes) : AppText.about(minutes)))
                    .liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
                    .accessibilityLabel(AppText.text("搭乘 %@ 站", ride.stopCount) + " · " + AppText.about(minutes))
                    .accessibilityIdentifier("journey-ride-time-\(index)")
            }.padding(.vertical, 6).alongRail(rail)
            // The filled end of the line is where to get off, as the ring is where to board.
            TripStop(name: ride.alighting.localizedName, chinese: ride.alighting.name, clock: clock.map { exact ? $0.alight : AppText.text("約 %@", $0.alight) },
                     mark: .alight(tint), above: rail, below: .walk, spoken: AppText.text("在「%@」下車", ride.alighting.localizedName), faded: ridden)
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
        TimelineView(.periodic(from: .now, by: 15)) { timeline in
            let eta = model.snapshot.estimates.value(routeID: ride.route.parentID, stopID: ride.boarding.id, at: timeline.date)
            VStack(alignment: .leading, spacing: 4) {
                // Live arrivals say nothing about a trip planned for later.
                if model.planner.scheduledDeparture == nil {
                let wait = self.wait ?? (ride.route.mode == .bus ? model.metadata.scheduledArrival(ride.boarding, at: timeline.date, unless: model.snapshot.estimates)?.label ?? EstimateFeed.label(eta) : model.metroWaitLabel(ride, at: timeline.date))
                HStack(alignment: .firstTextBaseline, spacing: 5) { Image(systemName: "clock").foregroundStyle(MapChrome.secondaryText); Text(wait) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(ride.route.mode == .bus ? (self.wait ?? AppText.text("路線到站：%@", wait)) : wait)
                    .liveFont(.subheadline, weight: .medium).monospacedDigit()
                }
                let others = otherVariants, name = ride.route.localizedDisplayName
                if !others.isEmpty {
                    // Beside a 308A, 「308」 tells the rider nothing about which one this is: the stop does.
                    Text(others.contains { $0.localizedDisplayName.hasPrefix(name) } ? AppText.text("有些 %@ 不到「%@」，上車前請確認。", name, ride.alighting.localizedName)
                         : AppText.text("上車前請確認「%@」走法。", name)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
                }
                if self.wait == nil, let eta, eta >= 0, let duration = walk?.duration, duration > Double(eta) + 45 {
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
                        JourneyCarStage(planner: planner, call: TaxiCall(planner, option: option, index: index), index: index)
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
                            DockLine(symbol: cycling ? "bicycle" : "figure.walk", text: planner.walkingStatus(at: index, brief: true) ?? option.walks[index].timeLabel).accessibilityIdentifier("walking-live-status")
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
            .journeyDockSurface()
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
private extension View {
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
                    let wait = ride.route.mode == .bus ? boarding.label : model.metroWaitLabel(ride, at: date)
                    // Minutes are read at a glance; a status ("Outside operating hours") is a sentence and wraps.
                    let counts = wait.contains(where: \.isNumber)
                    Text(wait).liveFont(counts ? .title : .subheadline, weight: .bold, design: .rounded)
                        .monospacedDigit().multilineTextAlignment(large ? .leading : .trailing)
                        .lineLimit(counts ? 1 : 2).minimumScaleFactor(counts ? 0.55 : 0.85).fixedSize(horizontal: false, vertical: !counts)
                        .liveNumericText(wait, countsDown: true)
                        .accessibilityIdentifier("boarding-official-arrival")
                    let source = ride.route.mode != .bus ? model.metroWaitSource(ride, at: date, brief: true) : boarding.source
                    if !source.isEmpty { Text(source)
                        .liveFont(.caption, weight: .semibold).lineLimit(1).minimumScaleFactor(0.75)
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
                    // The first one is the banner's own; here it is only the button that follows it.
                    let repeated = index == 0 && !showsSource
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
            ApproachLine(tint: RouteTint.accent(for: ride.route.name), metres: metres, order: trains.map { $0.id }) {
                ForEach(trains) { train in button(train, leading: train.id == trains.first?.id) }
            }.accessibilityElement(children: .contain).accessibilityIdentifier("metro-boarding-arrivals")
        }
    }
    private func button(_ train: Coming, leading: Bool) -> some View {
        let followed: Bool = train.train.map { model.isFollowingTrain($0) } ?? false
        let hint: String = train.train == nil ? "" : followed ? AppText.text("停止追蹤") : AppText.text("追蹤")
        var spoken: String = leading ? AppText.text(ride.route.mode == .ferry ? "下一班船" : "下一班列車") : AppText.text("後續班次")
        spoken += "，" + train.label
        if followed { spoken += "，" + AppText.text("追蹤中") }
        return Button {
            if let id = train.train { model.toggleTrainTracking(id); Haptics.toggle(model.isFollowingTrain(id)) }
        } label: {
            ApproachStop(symbol: ride.route.mode.symbol, tint: RouteTint.accent(for: ride.route.name), text: train.label, leading: leading, followed: followed)
        }
        .buttonStyle(PhonePressStyle()).allowsHitTesting(train.train != nil)
        .accessibilityLabel(spoken).accessibilityHint(hint).accessibilityIdentifier(train.identifier)
    }
}

private struct MetroOnboardSummary: View {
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

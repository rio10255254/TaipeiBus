import MapKit
import SwiftUI
import TransitCore

// Stops, routes and vehicles: search, and the page of each.

struct TransitPanel: View {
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
                let arrival = display.prediction != nil ? model.approachLabel(display, routeID: route.parentID, stopID: stop.id, at: date) : AppText.text("時間待確認")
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

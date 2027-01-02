import MapKit
import SwiftUI
import TransitCore

// The routes to choose from: the open card, the rows beneath it, and why each takes as long as it does.

/// Route signs wrap as complete segments instead of shrinking a mixed trip into tiny text.
struct JourneyChainLayout: Layout {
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
struct BetterRouteOutline: ViewModifier {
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
struct BetterRouteAlerts: ViewModifier {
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
            // The cards are timed anew every quarter of a minute; the order follows at the same moments.
            .task {
                while !Task.isCancelled {
                    let now = Date().timeIntervalSince1970
                    do { try await Task.sleep(for: .seconds(15.05 - now.truncatingRemainder(dividingBy: 15))) } catch { return }
                    planner.passTime()
                }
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
    /// A taxi all the way has its own place below the list, unless it is the recommendation.
    private func comparisons(at date: Date) -> [JourneyOption] {
        let options = Dictionary(planner.options.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return SteadyOrder.beside(planner.selectedID ?? planner.featuredOptions.first?.id, in: planner.shownOptions.filter { !$0.taxiOnly }.map(\.id),
                                  lead: planner.options.first?.id) { id in
            options[id].flatMap { model.journeyDuration($0, at: date) }?.unknownWaits == 0
        }.compactMap { options[$0] }
    }
    /// The route being read, open, and the ones worth weighing against it, closed, in one list whose order
    /// stays the same whichever is open.
    private func listed(at date: Date) -> [JourneyOption] {
        guard let shown = planner.selected ?? planner.featuredOptions.first else { return [] }
        let ids = Set([shown.id] + comparisons(at: date).map(\.id))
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
                let rows = listed(at: date), open = planner.selectedID ?? rows.first?.id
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
                if spacious {
                    let others = comparisons(at: date)
                    if !others.isEmpty { VStack(spacing: 8) { ForEach(others) { comparison($0, at: date) } }.padding(.top, 10) }
                }
                HStack(spacing: 8) {
                    Button(action: expand) {
                        HStack(spacing: 4) {
                            Text(AppText.text("全部路線"))
                            if planner.options.count > listed(at: date).count { Text("\(planner.options.count)").monospacedDigit() }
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
                    if planner.checkingWalks { comparing } else if let taxi = waitingTaxi(at: date) { taxiChip(taxi, at: date) }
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
    private func waitingTaxi(at date: Date) -> JourneyOption? {
        planner.options.first { $0.taxiOnly }.flatMap { taxi in listed(at: date).contains { $0.id == taxi.id } ? nil : taxi }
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
        usable(option) && model.laterDeparture(option) == nil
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
                if let leave = model.laterDeparture(option) { remindButton(option, leave).frame(width: 66, height: 64) }
                else { startHereButton(option).frame(width: 66, height: 64) }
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
    private func remindButton(_ option: JourneyOption, _ leave: Date) -> some View {
        DepartureReminderButton(model: model, reminders: model.departures, option: option, leave: leave)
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
        } else if let leave = model.laterDeparture(option) {
            remindButton(option, leave)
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
        guard let timing, timing.idleSeconds - (shown?.idleSeconds ?? 0) >= TripRanking.shortestHold else { return nil }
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
                Text(first.boarding.localizedName + " → " + last.alighting.localizedName).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).lineLimit(spacious ? nil : 1)
            }
            if let unavailable = planner.unavailableBoarding(option) {
                Text(unavailable.route + " · " + (unavailable.status == JourneyPlannerModel.missedTrainStatus ? AppText.text("來不及搭了") : EstimateFeed.label(unavailable.status))).liveFont(.caption).foregroundStyle(MapChrome.secondaryText)
            }
        }
    }
}

struct JourneySavedShortcuts: View {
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

struct JourneyArrivalTime: View {
    let duration: JourneyDuration
    var body: some View {
        Text(duration.expectedArrivalLabel + (duration.timeZoneNote().map { " · " + $0 } ?? ""))
            .liveNumericText(duration.expectedArrivalLabel)
            .liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct JourneyTimingExplanation: View {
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

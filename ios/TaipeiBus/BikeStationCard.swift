import SwiftUI
import TransitCore

/// The card under the map for a tapped YouBike dock: how many bikes and empty docks the
/// station last reported, how old that report is, and the nearest station with bikes when
/// this one has none. Counts are the operator's, not a prediction by this app.
struct BikeStationCard: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: TransitAppModel
    let station: BikeStation
    let distance: Double?
    let close: () -> Void
    var returning = false
    var embedded = false

    private var dock: BikeDock? { model.bikeDock(station.id) }
    private func tint(_ supply: BikeSupply) -> Color {
        Color(liveHex: NativeBusMap.Coordinator.bikeTint(supply, dark: colorScheme == .dark))
    }
    /// A station with nothing to rent is only useful with somewhere else to walk to.
    private func alternative(at date: Date) -> (station: BikeStation, distance: Double)? {
        guard BikeSupply.level(dock, at: date, returning: returning) == .empty else { return nil }
        return model.bikeNetwork.stations(near: station.coordinate, radius: 500, limit: 8)
            .first { other in
                guard other.id != station.id else { return false }
                let level = BikeSupply.level(model.bikeDock(other.id), at: date, returning: returning)
                return level == .plenty || level == .few
            }
            .map { ($0, $0.coordinate.distance(to: station.coordinate)) }
    }
    private func reportLabel(_ dock: BikeDock?, at date: Date) -> String {
        guard let dock else { return live.text("資料更新中") }
        if !dock.isFresh(at: date) { return live.text("資料延遲") }
        if !dock.active { return live.text("暫停服務") }
        let minutes = Int(max(0, date.timeIntervalSince(dock.observedAt)) / 60)
        return minutes < 1 ? live.text("剛剛更新") : AppText.text("%@ 分前更新", minutes)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { timeline in
            let now = timeline.date
            let dock = self.dock
            let bikes = BikeSupply.level(dock, at: now)
            let docks = BikeSupply.level(dock, at: now, returning: true)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: returning ? "parkingsign.circle.fill" : "bicycle").liveFont(.subheadline, weight: .semibold).foregroundStyle(.white)
                        .frame(width: 36, height: 36).background(Circle().fill(tint(returning ? docks : bikes)))
                        // A new station bounces its mark; the colour follows its supply.
                        .symbolBounce(station.id).smoothChanges(returning ? docks : bikes)
                    VStack(alignment: .leading, spacing: 2) {
                        BilingualName(chinese: station.name, english: station.englishName)
                            .liveFont(.headline, weight: .semibold).lineLimit(2)
                        Text([live.text("YouBike 站點"), station.localizedDistrict,
                              distance.map { distanceLabel($0) } ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                            .liveFont(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button(action: close) { CloseGlyph() }.buttonStyle(.plain).accessibilityLabel(live.text("關閉"))
                        .accessibilityIdentifier("bike-station-close")
                }
                HStack(spacing: 14) {
                    count(live.text("可借"), value: dock?.rentable, supply: bikes)
                    count(live.text("可還"), value: dock?.returnable, supply: docks)
                    Spacer(minLength: 0)
                    Text(reportLabel(dock, at: now)).liveFont(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("bike-station-report")
                }
                if returning {
                    Text(dock?.availableCount(returning: true, at: now).map { AppText.text("目前可還 %@ 格", $0) } ?? live.text("空位待確認"))
                        .liveFont(.headline, weight: .semibold).foregroundStyle(tint(docks))
                        .accessibilityIdentifier("bike-station-return-status")
                }
                if let nearest = alternative(at: now) {
                    Button { model.selectBikeStation(nearest.station.id, returning: returning) } label: {
                        HStack(spacing: 8) {
                            ContinuousMotion { running in
                                Image(systemName: "figure.walk").liveFont(.caption, weight: .semibold)
                                    .symbolEffect(.pulse, options: .repeating, isActive: running)
                            }
                            Text(AppText.text(returning ? "附近可還 %@ · %@" : "最近可借 %@ · %@", nearest.station.localizedName, distanceLabel(nearest.distance)))
                                .liveFont(.subheadline, weight: .semibold).lineLimit(1)
                        }.padding(.horizontal, 14).frame(minHeight: 44)
                    }
                    .buttonStyle(MapActionStyle())
                    .accessibilityIdentifier("bike-station-alternative")
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .padding(.leading, 12).padding(.trailing, 0).padding(.vertical, 10)
            .modifier(BikeStationSurface(embedded: embedded, shape: live.shape(.panel)))
            .accessibilityElement(children: .contain).accessibilityIdentifier("bike-station-card")
            .accessibilityLabel(AppText.text("YouBike %@，可借 %@，可還 %@", station.localizedName,
                                             dock?.availableCount(returning: false, at: now).map(String.init) ?? live.text("未知"),
                                             dock?.availableCount(returning: true, at: now).map(String.init) ?? live.text("未知")))
        }
    }

    private func count(_ title: String, value: Int?, supply: BikeSupply) -> some View {
        HStack(spacing: 6) {
            Circle().fill(tint(supply)).frame(width: 9, height: 9)
            Text(title).liveFont(.caption).foregroundStyle(.secondary)
            let figure = supply == .unknown || supply == .suspended ? "–" : "\(value ?? 0)"
            Text(figure).liveFont(.headline, weight: .semibold).monospacedDigit().liveNumericText(figure)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct BikeStationSurface: ViewModifier {
    let embedded: Bool
    let shape: RoundedRectangle
    @ViewBuilder func body(content: Content) -> some View {
        if embedded { content }
        else { content.phoneGlass(in: shape) }
    }
}

/// Presented by the currently visible sheet (or the map during navigation), so
/// inspecting a dock never replaces the trip or changes its navigation phase.
private struct BikeStationDetailsPresentation: ViewModifier {
    @ObservedObject var model: TransitAppModel
    let active: Bool
    /// The sheet is as tall as what it says, so the counts never float in an empty half screen.
    @State private var height: CGFloat = 190
    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { active && model.selectedBikeStation != nil },
            set: { if !$0 && active { model.selectedBikeStationID = nil } })) {
            if let station = model.selectedBikeStation {
                BikeStationCard(model: model, station: station, distance: nil,
                    close: { model.selectedBikeStationID = nil }, returning: model.selectedBikeStationReturning, embedded: true)
                    .padding(18).padding(.top, 8)
                    .fixedSize(horizontal: false, vertical: true)
                    .background { GeometryReader { card in Color.clear.preference(key: BikeSheetHeightKey.self, value: card.size.height) } }
                    .frame(maxHeight: .infinity, alignment: .top)
                    .onPreferenceChange(BikeSheetHeightKey.self) { value in
                        guard value > 0, abs(value - height) > 1 else { return }
                        DispatchQueue.main.async { height = value }
                    }
                    .presentationDetents([.height(height)])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(.regularMaterial)
            }
        }
    }
}

private struct BikeSheetHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension View {
    func bikeStationDetails(model: TransitAppModel, active: Bool = true) -> some View {
        modifier(BikeStationDetailsPresentation(model: model, active: active))
    }
}

/// The two stations of a ride beside the trip controls.
struct JourneyBikeStations: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var model: TransitAppModel
    let bike: BikeLeg
    let index: Int
    var body: some View {
        (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))) {
            BikeStationStop(model: model, station: bike.pickup, returning: false, index: index, compact: true)
            BikeStationStop(model: model, station: bike.dropoff, returning: true, index: index, compact: true)
        }
    }
}
/// Where the bike is picked up or returned, with what is there now: a stop on the itinerary's line, or
/// (`compact`) a button beside the trip controls.
struct BikeStationStop: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: TransitAppModel
    let station: BikeStation
    let returning: Bool
    let index: Int
    var compact = false
    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { timeline in
            let dock = model.bikeDock(station.id)
            let count = dock?.availableCount(returning: returning, at: timeline.date)
            // The counts carry the only colour: enough, few or none.
            let tint = Color(liveHex: NativeBusMap.Coordinator.bikeTint(BikeSupply.level(dock, at: timeline.date, returning: returning), dark: colorScheme == .dark))
            let status = count.map { AppText.text(returning ? "可還 %@ 格" : "可借 %@ 輛", $0) }
                ?? AppText.text(dock?.active == false ? "暫停服務" : returning ? "空位待確認" : "車輛待確認")
            Group {
                if compact {
                    Button(action: open) { chip(status, count: count, tint: tint) }.buttonStyle(MapActionStyle(tint: Color.primary))
                } else {
                    Button(action: open) { stop(status, count: count, tint: tint) }.buttonStyle(PhonePressStyle())
                }
            }
            .accessibilityIdentifier("journey-bike-\(returning ? "dropoff" : "pickup")-\(index)")
            .accessibilityLabel(AppText.text(returning ? "還車站 %@，%@" : "借車站 %@，%@", station.localizedName, status))
        }
    }
    private func open() { model.selectBikeStation(station.id, returning: returning) }
    private func chip(_ status: String, count: Int?, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: returning ? "parkingsign.circle" : "bicycle").liveFont(.subheadline).frame(minWidth: 22)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(AppText.text(returning ? "還車" : "借車")).liveFont(.caption).foregroundStyle(.secondary)
                    Text(status).liveFont(.caption, weight: .semibold).monospacedDigit().foregroundStyle(tint).liveNumericText(count)
                }
                // 「仁愛路四段49…」: what tells one of these from the next stands at the end.
                Text(station.localizedName).liveFont(.caption, weight: .medium).lineLimit(1).minimumScaleFactor(0.9).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: .infinity, minHeight: 48).foregroundStyle(Color.primary).contentShape(Rectangle())
    }
    private func stop(_ status: String, count: Int?, tint: Color) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(station.localizedName).liveFont(.body, weight: .semibold).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                HStack(spacing: 5) {
                    Text(AppText.text(returning ? "還車" : "借車")).foregroundStyle(MapChrome.secondaryText)
                    Text(status).fontWeight(.semibold).monospacedDigit().foregroundStyle(tint).liveNumericText(count)
                }.liveFont(.subheadline)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").liveFont(.caption).foregroundStyle(.tertiary)
        }
        .padding(.leading, TripRail.width + TripRail.gap).padding(.vertical, 6).frame(minHeight: 48).foregroundStyle(Color.primary)
        .background(alignment: .leading) {
            VStack(spacing: 0) {
                (returning ? TripRail.ride(MapChrome.positive) : .walk).line.frame(maxHeight: .infinity)
                Group {
                    if returning { Circle().fill(MapChrome.positive) } else { Circle().strokeBorder(MapChrome.positive, lineWidth: 4) }
                }.frame(width: 18, height: 18)
                (returning ? TripRail.walk : .ride(MapChrome.positive)).line.frame(maxHeight: .infinity)
            }.frame(width: TripRail.width).accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}

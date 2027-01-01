import MapKit
import SwiftUI
import TransitCore

extension BusRoute {
    /// What the sign says: a bus or a train by its name (「自強3000 125」), a metro line by its code.
    var signName: String { mode.isMetro && !lineCode.isEmpty ? lineCode : localizedName }
    /// The name where room is short: a train without its number, a metro line by name in Chinese.
    var chainName: String {
        if mode.isTrain { return localizedName.split(separator: " ").dropLast().joined(separator: " ") }
        return mode == .bus || AppLanguage.current != .english ? localizedName : lineCode
    }
}

enum RailClock {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "Asia/Taipei")!
        return calendar
    }()
    /// When to set out for a train: the day is said only when it is not the train's own.
    static func leave(_ date: Date, for train: Date, now: Date) -> String {
        if calendar.isDate(date, inSameDayAs: train) { return label(date, now: date) }
        return calendar.isDateInToday(date) ? AppText.text("今天 %@", label(date, now: date)) : label(date, now: now)
    }
    /// 「09:12」, with the day in front when it is not today: 「明天 06:30」, 「12/27 06:30」.
    static func label(_ date: Date, now: Date = Date()) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let clock = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        if !calendar.isDate(date, inSameDayAs: now), calendar.isDateInTomorrow(date) { return AppText.text("明天 %@", clock) }
        return calendar.isDate(date, inSameDayAs: now) ? clock : "\(parts.month ?? 0)/\(parts.day ?? 0) " + clock
    }
}

enum RailLinks {
    static let highSpeed = URL(string: "https://irs.thsrc.com.tw/IMINT/")!
    static let tra = URL(string: "https://www.railway.gov.tw/tra-tip-web/tip/tip001/tip123/query")!
    static func booking(_ run: RailRun) -> URL { run.kind == .hsr ? highSpeed : tra }
}

/// The train that decides the trip, on its card: when it leaves, from where, and when to set out for it.
struct TrainSummaryLine: View {
    @Environment(\.liveSettings) private var live
    let option: JourneyOption
    let duration: JourneyDuration?
    let started: Bool
    var body: some View {
        if let ride = option.rides.first(where: { $0.train != nil }), let run = ride.train {
            // The clocks are never cut short: with large letters the station's name gives way, it is on the map and in the steps.
            ViewThatFits(in: .horizontal) {
                line(ride, run, station: true).fixedSize(horizontal: true, vertical: false)
                line(ride, run, station: false).fixedSize(horizontal: true, vertical: false)
                line(ride, run, station: false).minimumScaleFactor(0.7)
            }.liveFont(.footnote).monospacedDigit().lineLimit(1)
                .accessibilityElement(children: .combine).accessibilityIdentifier("journey-train-" + option.id)
        } else if !started, let duration, let leave = duration.leaveBy(option.rides) {
            // Hours before the next bus, or the first of the morning, the card says when to set out for it.
            HStack(spacing: 5) {
                Image(systemName: duration.overnight ? "moon.zzz.fill" : "clock").foregroundStyle(MapChrome.secondaryText).accessibilityHidden(true)
                Text(AppText.text("最晚 %@ 出發", RailClock.label(leave, now: duration.referenceDate))).fontWeight(.semibold)
            }.liveFont(.footnote).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                .accessibilityElement(children: .combine).accessibilityIdentifier("journey-leave-" + option.id)
        }
    }
    private func line(_ ride: TransitRide, _ run: RailRun, station: Bool) -> some View {
        let now = duration?.referenceDate ?? Date(), spare = duration?.spareMinutes(option.rides) ?? 99, clock = RailClock.label(run.departure, now: now)
        return HStack(spacing: 5) {
            Image(systemName: ride.route.mode.symbol).foregroundStyle(RouteTint.accent(for: ride.route.name))
            Text(station ? AppText.text("%@ %@ 開", clock, ride.boarding.localizedName) : AppText.text("%@ 開", clock)).fontWeight(.semibold)
            if spare < 4 {
                Text(AppText.text("時間較趕")).foregroundStyle(MapChrome.caution)
            } else if !started, let leave = duration?.leaveBy(option.rides) {
                Text(AppText.text("最晚 %@ 出發", RailClock.leave(leave, for: run.departure, now: now))).foregroundStyle(MapChrome.secondaryText)
            }
        }
    }
}

/// The other trains of the same trip: one tap takes the earlier or later one.
struct TrainChoices: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var planner: JourneyPlannerModel
    let option: JourneyOption
    let ride: TransitRide
    private struct Choice: Identifiable { let id: String; let trip: TransitTrip?; let run: RailRun }
    private var choices: [Choice] {
        guard let trip = option.trip, let run = ride.train, trip.trainIndexes.first.map({ trip.rides[$0].id }) == ride.id else { return [] }
        let others = trip.later.compactMap { other in other.trainIndexes.first.flatMap { index in other.rides[index].train.map { Choice(id: other.id, trip: other, run: $0) } } }
            .filter { $0.run.departure > Date() }
        guard !others.isEmpty else { return [] }
        return ([Choice(id: trip.id, trip: nil, run: run)] + others).sorted { $0.run.departure < $1.run.departure }
    }
    var body: some View {
        let choices = choices
        if !choices.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(choices) { choice in
                        let current = choice.trip == nil
                        Button { if let trip = choice.trip { planner.chooseTrain(trip, for: option) } } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(RailClock.label(choice.run.departure)).liveFont(.subheadline, weight: .bold)
                                Text(choice.run.kind.localizedName).liveFont(.caption2).foregroundStyle(current ? Color.white.opacity(0.85) : MapChrome.secondaryText)
                            }.monospacedDigit().padding(.horizontal, 12).frame(minHeight: 44)
                                .foregroundStyle(current ? Color.white : Color.primary)
                                .background(current ? AnyShapeStyle(RouteTint.color(for: ride.route.name)) : AnyShapeStyle(Color(uiColor: .tertiarySystemFill)), in: live.shape(.row))
                                .contentShape(live.shape(.row))
                        }.buttonStyle(PhonePressStyle())
                            .accessibilityLabel(AppText.text("%@ %@，%@ 抵達", RailClock.label(choice.run.departure), choice.run.title, RailClock.label(choice.run.arrival)))
                            .accessibilityAddTraits(current ? .isSelected : [])
                            .accessibilityIdentifier("train-choice-" + choice.run.number)
                    }
                }
            }.accessibilityIdentifier("train-choices")
        }
    }
}

/// Under a train in the steps: the fare, where the times come from, and the way to a ticket.
struct TrainFacts: View {
    @Environment(\.liveSettings) private var live
    let run: RailRun
    var delay: Int?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if let fare = run.fare { Text(AppText.text("全票 %@ 元", fare)).liveFont(.subheadline, weight: .semibold).monospacedDigit() }
                if run.reserved {
                    Link(destination: RailLinks.booking(run)) {
                        HStack(spacing: 4) { Text(AppText.text("官方訂票")); Image(systemName: "arrow.up.right") }
                            .liveFont(.subheadline, weight: .semibold).padding(.horizontal, 12).frame(minHeight: 34)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule()).frame(minHeight: 44)
                    }.accessibilityIdentifier("train-booking")
                }
            }
            TrainTimeNote(delay: delay)
        }
    }
}

/// Under a train's times: that they are the timetable's, or how late TRA says it runs.
struct TrainTimeNote: View {
    @Environment(\.liveSettings) private var live
    let delay: Int?
    var body: some View {
        if let delay {
            Label(TransitAppModel.trainNote(delay: delay), systemImage: delay == 0 ? "checkmark.circle.fill" : "clock.badge.exclamationmark")
                .liveFont(.subheadline, weight: .semibold).foregroundStyle(delay == 0 ? MapChrome.positive : MapChrome.caution)
                .accessibilityIdentifier("train-delay")
        } else { Text(TransitAppModel.trainNote(delay: nil)).liveFont(.caption).foregroundStyle(MapChrome.secondaryText) }
    }
}

/// Waiting for a train: when it leaves, how long that is, and the ones after it.
struct TrainBoardingRows: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let ride: TransitRide
    let run: RailRun
    let date: Date
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(AppText.text("%@ 開", RailClock.label(run.departure, now: date))).liveFont(.headline).monospacedDigit()
                Spacer(minLength: 8)
                Text(AppText.text("%@ 抵達", RailClock.label(run.arrival, now: date))).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
            }
            let late = model.delay(of: run, at: date), leaves = run.departure.addingTimeInterval(Double(late ?? 0) * 60)
            if leaves < date { Text(AppText.text("表定時間已過，請看月台告示")).liveFont(.subheadline).foregroundStyle(MapChrome.caution) }
            if let option = model.planner.selected { TrainChoices(planner: model.planner, option: option, ride: ride) }
            TrainTimeNote(delay: late)
        }.padding(.vertical, 6).accessibilityElement(children: .contain).accessibilityIdentifier("train-boarding")
    }
}

/// A TRA or high-speed station's own departure board.
struct RailStationBoard: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    let station: Station
    @State private var departures: [RailDeparture]?
    @State private var attempt = 0
    @State private var shown = 8
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { timeline in
            let late = { (row: RailDeparture) in model.delay(number: row.train.shownNumber, operatorID: row.train.operatorID, departure: row.departure, at: timeline.date) }
            // One that is late has not gone when its time has.
            let rows = (departures ?? []).filter { $0.departure.addingTimeInterval(Double(late($0) ?? 0) * 60) > timeline.date.addingTimeInterval(-30) }
            VStack(alignment: .leading, spacing: 0) {
                Label { Text(AppText.text("接下來的列車")) } icon: { Image(systemName: station.mode.symbol).foregroundStyle(MapChrome.secondaryText) }
                    .liveFont(.subheadline, weight: .semibold).padding(.bottom, 4)
                Text(rows.contains { late($0) != nil } ? AppText.text("誤點依台鐵公告，其餘為時刻表時間") : AppText.text("時刻表時間，未含誤點")).liveFont(.caption).foregroundStyle(.secondary).padding(.bottom, 6)
                if departures == nil { LoadingRows(count: 3, label: live.text("查詢中")) }
                else if rows.isEmpty {
                    Text(AppText.text("暫時查不到這站的列車，請稍後再試")).liveFont(.subheadline).foregroundStyle(.secondary).padding(.top)
                    Button(AppText.text("重試")) { attempt += 1 }.secondaryAction().padding(.vertical, 8).accessibilityIdentifier("rail-board-retry")
                }
                ForEach(rows.prefix(shown)) { row in
                    let terminus = model.metadata.rail.station(row.terminusID)?.localizedName ?? ""
                    HStack(spacing: 12) {
                        Text(RailClock.label(row.departure, now: timeline.date)).liveFont(.title3, weight: .bold).monospacedDigit()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AppText.text("往 %@", terminus)).liveFont(.body, weight: .medium).lineLimit(1)
                            Text(row.train.kind.localizedName + " " + row.train.shownNumber).liveFont(.footnote, weight: .semibold)
                                .foregroundStyle(RouteTint.ink(for: row.train.kind.name + " " + row.train.shownNumber))
                        }
                        Spacer(minLength: 4)
                        let behind = late(row), minutes = max(0, Int(row.departure.addingTimeInterval(Double(behind ?? 0) * 60).timeIntervalSince(timeline.date) / 60))
                        VStack(alignment: .trailing, spacing: 2) {
                            if minutes < 60 { Text(AppText.minutes(minutes)).liveFont(.subheadline).foregroundStyle(.secondary).monospacedDigit() }
                            if let behind {
                                Text(behind == 0 ? AppText.text("準點") : AppText.text("晚 %@ 分", behind)).liveFont(.footnote, weight: .semibold).monospacedDigit()
                                    .foregroundStyle(behind == 0 ? MapChrome.positive : MapChrome.caution)
                            }
                        }
                    }.frame(minHeight: 52).accessibilityElement(children: .combine).accessibilityIdentifier("rail-departure-" + row.train.number)
                    Divider()
                }
                if rows.count > shown {
                    Button { shown += 12 } label: { Text(AppText.text("更多班次")).liveFont(.subheadline, weight: .semibold).frame(maxWidth: .infinity, minHeight: 44) }
                }
                Link(destination: station.mode == .highSpeed ? RailLinks.highSpeed : RailLinks.tra) {
                    HStack(spacing: 4) { Text(AppText.text("官方訂票")); Image(systemName: "arrow.up.right") }.liveFont(.subheadline, weight: .semibold).frame(minHeight: 44)
                }
            }
        }
        .task(id: "\(station.id)|\(attempt)") {
            departures = nil; shown = 8
            departures = await RailTimetableStore.shared.departures(from: station.id, after: Date().addingTimeInterval(station.mode == .train ? -3_600 : 0), limit: 90)
        }
    }
}

/// Driving to a station is left to a map app that knows the traffic.
@MainActor func openDriving(_ leg: WalkingLeg, to name: String) {
    let target = MKMapItem(placemark: MKPlacemark(coordinate: leg.to.locationCoordinate)); target.name = name
    target.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDriving])
}

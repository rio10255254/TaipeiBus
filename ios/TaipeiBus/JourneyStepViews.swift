import MapKit
import SwiftUI
import TransitCore

// One route from door to door: each walk, ride, bike and car in turn.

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
                    TimelineView(.together(15)) { timeline in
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
                TimelineView(.together(15)) { timeline in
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
                                 clock: duration.flatMap { $0.unknownWaits > 0 ? nil : AppText.text("約 %@", $0.arrivalClock) },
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
            VStack(spacing: 0) { above.line.frame(maxHeight: .infinity); symbol.dynamicTypeSize(...DynamicTypeSize.xLarge); below.line.frame(maxHeight: .infinity) }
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
    /// A place in the fields or deep in its grounds: what the map cannot show is said.
    private var offPath: String? {
        if leg.drives || leg.internalTransfer { return nil }
        if leg.offPathEnd > 0 { return AppText.text("最後約 %@ 地圖上沒有路，請看現場走", distanceLabel((leg.offPathEnd / 10).rounded() * 10)) }
        return leg.offPathStart > 0 ? AppText.text("一開始約 %@ 地圖上沒有路，請看現場走", distanceLabel((leg.offPathStart / 10).rounded() * 10)) : nil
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
                .foregroundStyle(walked ? MapChrome.positive : MapChrome.secondaryText).symbolFrame(24)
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
                    if let offPath { Text(offPath).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("journey-off-path-\(index)") }
                    if leg.drives, !option.hailed { Text(AppText.text("這段沒有合適的大眾運輸，可開車或搭計程車")).liveFont(.caption).foregroundStyle(MapChrome.secondaryText).fixedSize(horizontal: false, vertical: true) }
                }
            }
            Spacer(minLength: 0)
            // Of a trip by taxi the call stands at the bottom; here are the other companies, once that button names one.
            let named = option.taxiOnly && !planner.started && planner.scheduledDeparture == nil && !model.tripStartsElsewhere
            // On board there is no more car to call.
            let aboard = planner.carLeg == index && planner.carRide == .aboard
            if !walked, !aboard, leg.drives, !named || TaxiCall.usual != nil || TaxiCall.uberInstalled {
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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
    private var large: Bool { dynamicTypeSize.isAccessibilitySize || live.appearance.textScale > 1.25 }
    private var toward: some View {
        Text(ride.route.towardLabel(direction: ride.direction)).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).lineLimit(large ? nil : 2)
    }
    /// Where this ride stands in `duration.waits`: under way, what lies behind the rider is no longer in it.
    private var place: Int? {
        guard planner.started else { return index }
        switch planner.currentStep {
        case .walk(let now)?: return index >= now ? index - now : nil
        case .ride(let now)?: return index > now ? index - now : nil
        case nil: return nil
        }
    }
    /// When this ride is boarded and left, on the same clock as the arrival at the top of the page.
    private func times(at date: Date) -> (board: String, alight: String)? {
        guard let duration = model.journeyDuration(option, at: date), let place else { return nil }
        if planner.started, ride.train == nil {
            guard let ahead = duration.ahead, ahead.indices.contains(place) else { return nil }
            return (duration.clockLabel(after: ahead[place].board), duration.clockLabel(after: ahead[place].alight))
        }
        if let run = ride.train { return (RailClock.label(run.departure, now: duration.referenceDate), RailClock.label(run.arrival, now: duration.referenceDate)) }
        let riding = planner.ridingEstimates(option, at: duration.referenceDate).map(\.seconds)
        guard let times = duration.rideTimes(walking: option.walks.map { $0.duration ?? 0 }, riding: riding), times.indices.contains(index) else { return nil }
        return (duration.clockLabel(after: times[index].board), duration.clockLabel(after: times[index].alight))
    }
    /// When the rider gets to this ride's stop, before any wait there.
    private func reachesStop(at date: Date) -> Date? {
        if planner.started {
            guard let place, place > 0, let duration = model.journeyDuration(option, at: date), let ahead = duration.ahead, ahead.indices.contains(place) else { return nil }
            return date.addingTimeInterval(max(0, ahead[place].board - duration.waits[place].seconds))
        }
        guard let duration = model.journeyDuration(option, at: date), duration.waits.indices.contains(index),
              let times = duration.rideTimes(walking: option.walks.map { $0.duration ?? 0 }, riding: planner.ridingEstimates(option, at: duration.referenceDate).map(\.seconds)),
              times.indices.contains(index) else { return nil }
        return duration.referenceDate.addingTimeInterval(max(0, times[index].board - duration.waits[index].seconds))
    }
    /// How long the rider will wait once they are there. What is pulling in now is worth telling only to
    /// someone who could be on it: with ten minutes left to walk, 「進站中」 was about a train long gone.
    private func waitOnArrival(_ duration: JourneyDuration?) -> String? {
        guard let duration, let place, duration.waits.indices.contains(place) else { return nil }
        let wait = duration.waits[place]
        if wait.evidence == .unknown || (wait.evidence == .official && !wait.missedNext) { return nil }
        // Of a trip for later the clocks beside the stops tell enough, but not the half hour at a change of buses.
        if planner.scheduledDeparture != nil || duration.idleSeconds >= TripRanking.longWait, index == 0 || wait.seconds < 600 { return nil }
        let first = !planner.started ? index == 0 : planner.currentStep == .walk(index)
        if first, !wait.missedNext, let walk = option.walks[index].duration, walk <= 120 { return nil }
        return wait.expectedLabel
    }
    var body: some View {
        let rail = TripRail.ride(ridden ? tint.opacity(0.45) : tint)
        TimelineView(.together(15)) { timeline in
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
                    if !large { toward }
                    Spacer(minLength: 0)
                    if ride.train == nil { Button {
                        model.selectRoute(ride.route, direction: ride.direction, variantOnly: true, boardingStopID: ride.boarding.id); showMap()
                    } label: {
                        Text(model.metadata.isTimetabled(ride.route) ? AppText.text("看路線") : ride.route.mode == .bus ? AppText.text("看公車") : AppText.text(ride.route.id.hasPrefix("metro:TRTC") ? "看列車" : "看路線")).liveFont(.subheadline, weight: .semibold).foregroundStyle(ink).lineLimit(1).fixedSize()
                            .padding(.horizontal, 12).frame(minHeight: 34).background(tint.opacity(0.14), in: Capsule())
                            .frame(minHeight: 44)
                    }.buttonStyle(PhonePressStyle()) }
                }
                // Between the badge and the button only 「往 …」 was left of it, and with it which way to go.
                if large { toward }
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
                    TimelineView(.together(15)) { timeline in
                        VStack(alignment: .leading, spacing: 5) {
                            let duration = planner.started ? model.journeyDuration(option, at: timeline.date) : planner.duration(option, at: timeline.date), wait = waitOnArrival(duration)
                            // 「末班已過」 is about tonight, not about a trip that sets out in the morning.
                            let later = (duration?.idleSeconds ?? 0) >= TripRanking.longWait
                            // 「候車約 51 分」 beside 「最晚 05:03 出發」 counted the time still spent at home.
                            if duration?.waitsAtHome(index) != true, !later || wait != nil {
                                JourneyArrivalView(model: model, ride: ride, walk: option.walks[index], wait: wait, note: place.flatMap { duration?.changeNote($0) })
                            }
                            if !later {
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

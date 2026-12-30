import SwiftUI
import TransitCore

/// 「也可搭」: the other buses that go from this stop to the same place, soonest first. A tap takes one instead, so what the
/// app then says is about the bus the rider is really on.
struct CompanionBusRow: View {
    @Environment(\.liveSettings) private var live
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: TransitAppModel
    @ObservedObject var planner: JourneyPlannerModel
    let ride: TransitRide
    /// Seconds from `date` until the rider can be at the stop.
    var reach: Double = 0
    /// For a stop reached later, `date` is when; then the routes are named in the order they come, without minutes.
    var now = true
    let date: Date

    private func minutes(_ bus: CompanionBus) -> String? {
        guard now, let seconds = bus.seconds, seconds < 3_600 else { return nil }
        if seconds < 60 { return AppText.text("即將到站") }
        return bus.live ? AppText.minutes(Int(seconds / 60)) : AppText.text("約 %@ 分", Int((seconds / 60).rounded()))
    }

    var body: some View {
        let buses = Array(CompanionBus.list(model.companions(of: ride), metadata: model.metadata, estimates: model.snapshot.estimates, at: date, reach: reach, live: now).prefix(12))
        if !buses.isEmpty {
            let own = CompanionBus.list([ride], metadata: model.metadata, estimates: model.snapshot.estimates, at: date, reach: reach, live: now).first?.seconds
            // Only the first can be worth pointing at, and only when it saves a real wait.
            let sooner = !now ? nil : buses.first.flatMap { bus in bus.seconds.flatMap { $0 + 90 <= (own ?? .infinity) ? bus.id : nil } }
            HStack(spacing: 8) {
                Text(AppText.text("也可搭")).liveFont(.footnote).foregroundStyle(MapChrome.secondaryText).fixedSize().accessibilityHidden(true)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) { ForEach(buses) { bus in chip(bus, sooner: bus.id == sooner) } }
                        .animation(reduceMotion ? nil : InterfaceMotion.content, value: buses.map(\.id))
                }.scrollClipDisabled()
            }.accessibilityElement(children: .contain).accessibilityIdentifier("companion-buses")
        }
    }

    private func chip(_ bus: CompanionBus, sooner: Bool) -> some View {
        let time = minutes(bus), name = bus.ride.route.localizedName
        return Button { planner.chooseBus(bus.ride, insteadOf: ride) } label: {
            HStack(spacing: 5) {
                RouteBadge(name: name, tintName: bus.ride.route.name, compact: true)
                if let time {
                    Text(sooner ? AppText.text("先到") + " " + time : time).liveFont(.footnote, weight: sooner ? .bold : .medium).monospacedDigit()
                        .foregroundStyle(sooner ? Color.primary : MapChrome.secondaryText).liveNumericText(time, countsDown: true)
                }
            }
            .padding(.leading, 3).padding(.trailing, time == nil ? 3 : 10).frame(minHeight: 32)
            .background(sooner ? AnyShapeStyle(MapChrome.positive.opacity(0.18)) : AnyShapeStyle(Color(uiColor: .tertiarySystemFill)), in: Capsule())
            .fixedSize().frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(PhonePressStyle())
            .accessibilityLabel(AppText.text("改搭 %@", name) + (time.map { "，" + $0 } ?? ""))
            .accessibilityIdentifier("companion-bus-" + bus.ride.route.name)
    }
}

import MapKit
import SwiftUI
import TransitCore
import UIKit

/// One ride to call a car for: a whole trip, or the stretch to or from a station.
struct TaxiCall {
    let option: JourneyOption
    let index: Int
    /// The place as a driver knows it: its Chinese name, whatever language the app is in.
    let name: String
    let localizedName: String
    let address: String
    /// Where the car should come, when that is not simply where the phone is.
    let pickup: String
    let fromHere: Bool
    /// The same for the rider who has to go and stand there; nil when the car comes to where they are.
    let meetingPoint: String?
    private let planner: JourneyPlannerModel
    /// The trip leaves at a time chosen for later. Uber opens on a ride for now: the rider sets the time there first.
    @MainActor var later: Bool { planner.scheduledDeparture != nil && !planner.started }
    var leg: WalkingLeg { option.walks[index] }

    @MainActor init(_ planner: JourneyPlannerModel, option: JourneyOption, index: Int) {
        self.planner = planner; self.option = option; self.index = index
        let leg = option.walks[index], access = leg.stationAccess
        if option.rides.indices.contains(index) {
            let stop = option.rides[index].boarding
            name = Self.station(stop, exit: access?.entering == true ? access?.exit : nil); localizedName = stop.localizedName; address = ""
        } else {
            name = planner.destination?.name ?? ""; localizedName = planner.destination?.localizedName ?? AppText.text("目的地")
            address = planner.destination?.address ?? ""
        }
        fromHere = index == 0 && planner.usingLocation
        // Coming up from a station the phone does not know its place yet: the car is sent to the exit instead.
        pickup = index > 0 && option.rides.indices.contains(index - 1)
            ? Self.station(option.rides[index - 1].alighting, exit: access?.entering == false ? access?.exit : nil) : planner.origin?.name ?? ""
        meetingPoint = fromHere ? nil : index > 0 && option.rides.indices.contains(index - 1)
            ? option.rides[index - 1].alighting.localizedName : planner.origin?.localizedName
    }
    /// 「捷運市政府站 2 號出口」, as it would be said to a driver.
    private static func station(_ stop: BusStop, exit: String?) -> String {
        guard stop.mode != .bus else { return stop.name }
        let system: String
        switch stop.mode {
        case .metro: system = "捷運"
        case .lightRail: system = "輕軌"
        case .gondola: system = "貓空纜車"
        case .highSpeed: system = "高鐵"
        case .train, .bus, .ferry: system = ""
        }
        let name = (stop.name.hasPrefix(system) ? "" : system) + stop.name + (stop.name.hasSuffix("站") ? "" : "站")
        return exit.map { name + " " + $0 + " 號出口" } ?? name
    }
    @MainActor func facts(at date: Date) -> String {
        let fare = leg.taxiFare(at: date)
        return [leg.timeLabel, fare.published ? AppText.text("車資約 %@ 元", String(fare.amount)) : nil].compactMap { $0 }.joined(separator: " · ")
    }
    @MainActor static var uberInstalled: Bool {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--test-uber-installed") { return true }
#endif
        // Asking the system crosses to another process, and views ask on every pass.
        if let known = uberKnown, Date().timeIntervalSince(known.date) < 20 { return known.installed }
        let installed = URL(string: "uber://").map { UIApplication.shared.canOpenURL($0) } == true
        uberKnown = (installed, Date())
        return installed
    }
    @MainActor private static var uberKnown: (installed: Bool, date: Date)?
    /// The trip starts first, so it is under way, with its place followed, while the rider is in Uber.
    /// Without Uber there is no car on its way yet, only an app to get.
    @MainActor func openUber() {
        guard Self.uberInstalled else { Self.uberKnown = nil; UIApplication.shared.open(UberLink.store); return }
        guard let link = UberLink.ride(from: fromHere ? nil : leg.from, pickup: pickup, to: leg.to, name: name, address: address) else { return }
        called()
        UIApplication.shared.open(link) { opened in
            if !opened { Task { @MainActor in UIApplication.shared.open(UberLink.store) } }
        }
    }
    @MainActor func called() { planner.calledCar(option, index: index) }
}

/// Straight into Uber where it is installed; otherwise, and on a long press, every way to get a car. Its look is the caller's.
struct TaxiCallButton<Content: View>: View {
    let call: TaxiCall
    let date: Date
    /// Opens the choices even where Uber is installed.
    var choices = false
    /// False while the button is on the move: the tap was meant for what stood here before.
    var ready: () -> Bool = { true }
    @ViewBuilder let label: Content
    @State private var calling = false
    private var direct: Bool { !choices && !call.later && TaxiCall.uberInstalled }
    var body: some View {
        Button {
            guard ready() else { return }
            Haptics.selection()
            if direct { call.openUber() } else { calling = true }
        } label: { label }
            .accessibilityLabel(direct ? AppText.text("用 Uber 前往 %@", call.localizedName) : AppText.text("叫車前往 %@", call.localizedName))
            .contextMenu {
                if direct { Button { calling = true } label: { Label(AppText.text("其他叫車方式"), systemImage: "ellipsis.circle") } }
            }
            .sheet(isPresented: $calling) { TaxiSheet(call: call, date: date) }
    }
}
/// What such a button says: the name of the app it opens, or that it leads to the choices.
@MainActor var taxiCallTitle: String { TaxiCall.uberInstalled ? "Uber" : AppText.text("叫車") }

/// Uber first, then what to show the driver and the other ways.
private struct TaxiSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.liveSettings) private var live
    let call: TaxiCall
    let date: Date
    @State private var showingDriver = false
    /// Looked up again on return from the App Store.
    @State private var installed = TaxiCall.uberInstalled
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(call.localizedName).liveFont(.title2, weight: .bold).fixedSize(horizontal: false, vertical: true)
                            Text(call.facts(at: date)).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("taxi-facts")
                        }
                        Button { Haptics.selection(); call.openUber(); if installed { dismiss() } } label: {
                            Label(!installed ? AppText.text("下載 Uber") : call.later ? AppText.text("到 Uber 預約") : AppText.text("用 Uber 叫車"), systemImage: installed ? "car.fill" : "arrow.down.app").liveFont(.body, weight: .bold).frame(maxWidth: .infinity, minHeight: 50)
                        }.buttonStyle(MapActionStyle(prominent: true)).accessibilityIdentifier("taxi-uber")
                    }.padding(.vertical, 6)
                } footer: {
                    Text(installed ? call.later ? AppText.text("這趟是稍後出發。上車地點與目的地會帶進 Uber，請先在那裡選好時間再叫車。")
                         : AppText.text("上車地點與目的地會帶進 Uber，價格以 Uber 顯示為準。") : AppText.text("裝好 Uber 後回到這裡，就能直接帶入上車地點與目的地。"))
                }
                Section {
                    row(AppText.text("給司機看"), AppText.text("目的地大字卡"), symbol: "text.magnifyingglass", id: "taxi-driver-card", leaves: false) { showingDriver = true }
                    row(AppText.text("台灣大車隊"), AppText.text("手機直撥 55688"), symbol: "phone.fill", id: "taxi-phone") {
                        guard let url = URL(string: "tel:55688") else { return }
                        UIApplication.shared.open(url) { opened in if opened { Task { @MainActor in call.called(); dismiss() } } }
                    }
                    row(AppText.text("自己開車"), AppText.text("用 Apple 地圖導航"), symbol: "arrow.triangle.turn.up.right.diamond.fill", id: "taxi-drive") {
                        openDriving(call.leg, to: call.localizedName); dismiss()
                    }
                } footer: { Text(AppText.text("車資依當地跳表費率估算，塞車會更高。")) }
            }.contentMargins(.top, 6, for: .scrollContent).navigationTitle(AppText.text("叫車")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(AppText.text("取消")) { dismiss() }.accessibilityIdentifier("taxi-close") } }
        }.presentationDetents([.medium, .large])
            .modifier(OpaqueSheet())
            .onChange(of: scenePhase) { _, phase in if phase == .active { installed = TaxiCall.uberInstalled } }
            .fullScreenCover(isPresented: $showingDriver) { DriverCard(call: call) }
    }
    private func row(_ title: String, _ detail: String, symbol: String, id: String, leaves: Bool = true, action: @escaping () -> Void) -> some View {
        Button { Haptics.selection(); action() } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol).liveFont(.body, weight: .semibold).foregroundStyle(Color(accentInk: live.appearance.accentColor)).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).liveFont(.body, weight: .semibold).foregroundStyle(Color.primary)
                    Text(detail).liveFont(.footnote).foregroundStyle(MapChrome.secondaryText)
                }
                Spacer(minLength: 0)
                Image(systemName: leaves ? "arrow.up.right" : "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(MapChrome.secondaryText)
            }.frame(minHeight: 48).contentShape(Rectangle())
        }.accessibilityElement(children: .combine).accessibilityIdentifier(id)
    }
}

/// Held up to the driver: only the place, as large as the screen lets it be, and in Chinese.
struct DriverCard: View {
    @Environment(\.dismiss) private var dismiss
    let call: TaxiCall
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(verbatim: "請載我到").font(.title2.weight(.semibold)).foregroundStyle(Color.black.opacity(0.7))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.title3.weight(.bold)).foregroundStyle(Color.black).frame(width: 48, height: 48)
                        .background(Color.black.opacity(0.1), in: Circle())
                }.accessibilityLabel(AppText.text("關閉")).accessibilityIdentifier("driver-card-close")
            }
            Spacer(minLength: 0)
            Text(verbatim: call.name).font(.system(size: 64, weight: .heavy)).minimumScaleFactor(0.4).lineLimit(5)
                .accessibilityIdentifier("driver-card-name")
            if !call.address.isEmpty { Text(verbatim: call.address).font(.system(size: 30, weight: .semibold)).minimumScaleFactor(0.6).lineLimit(4) }
            Spacer(minLength: 0)
            if call.localizedName != call.name {
                Text(verbatim: call.localizedName).font(.title3).foregroundStyle(Color.black.opacity(0.7))
            }
        }.foregroundStyle(Color.black).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(Color(liveHex: "#FFD60A").ignoresSafeArea()).environment(\.colorScheme, .light)
    }
}

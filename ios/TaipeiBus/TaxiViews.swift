import CoreLocation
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
    /// The trip begins somewhere the rider is not: looked up for someone else, or for tomorrow. A car sent there now finds nobody.
    @MainActor var away: Bool { index == 0 && !planner.started && planner.startsElsewhere() }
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
    /// Whom the rider called last: the next time that one is a tap away.
    enum Company: String { case uber, taiwanTaxi = "55688" }
    @MainActor static var usual: Company? {
        get {
#if DEBUG
            if forgets { return usualInThisCheck }
#endif
            return UserDefaults.standard.string(forKey: "taxiCompany.v1").flatMap(Company.init)
        }
        set {
#if DEBUG
            if forgets { usualInThisCheck = newValue; return }
#endif
            UserDefaults.standard.set(newValue?.rawValue, forKey: "taxiCompany.v1")
        }
    }
#if DEBUG
    /// One interface check's choice is not the next one's.
    private static let forgets = ProcessInfo.processInfo.arguments.contains("--test-journey-selection")
    @MainActor private static var usualInThisCheck: Company?
#endif
    /// Uber takes the ride over in one tap; with 55688 there is something to say or to paste first.
    @MainActor static var uberAtOnce: Bool { uberInstalled && usual != .taiwanTaxi }
    /// The trip starts first, so it is under way, with its place followed, while the rider is in Uber.
    /// Without Uber there is no car on its way yet, only an app to get.
    @MainActor func openUber() {
        guard Self.uberInstalled else { Self.uberKnown = nil; UIApplication.shared.open(UberLink.store); return }
        guard let link = UberLink.ride(from: fromHere ? nil : leg.from, pickup: pickup, to: leg.to, name: name, address: address) else { return }
        called(); Self.usual = .uber
        UIApplication.shared.open(link) { opened in
            if !opened { Task { @MainActor in UIApplication.shared.open(UberLink.store) } }
        }
    }
    @MainActor func called() { planner.calledCar(option, index: index) }
    /// A ride being waited for already, or one of later, starts nothing now.
    @MainActor var startsNow: Bool { !later && !(planner.started && planner.carRide != .notCalled) }
    /// When the car should come, said in Chinese as the places are; nil for at once.
    @MainActor var time: String? {
        guard later, let date = planner.scheduledDeparture else { return nil }
        let format = DateFormatter(); format.locale = Locale(identifier: "zh_Hant_TW"); format.timeZone = TimeZone(identifier: "Asia/Taipei")
        format.dateFormat = "M 月 d 日（EEE）HH:mm"
        return format.string(from: date)
    }
}

/// Straight into Uber where that is what the rider takes; otherwise, and on a long press, every way to get a car. Its look is the caller's.
struct TaxiCallButton<Content: View>: View {
    let call: TaxiCall
    let date: Date
    /// Opens the choices even where one of them is the usual one.
    var choices = false
    /// False while the button is on the move: the tap was meant for what stood here before.
    var ready: () -> Bool = { true }
    @ViewBuilder let label: Content
    @State private var calling: TaxiSheet.Page?
    private var direct: Bool { !choices && !call.later && !call.away && TaxiCall.uberAtOnce }
    private var phones: Bool { !choices && TaxiCall.usual == .taiwanTaxi }
    var body: some View {
        Button {
            guard ready() else { return }
            Haptics.selection()
            if direct { call.openUber() } else { calling = phones ? .taiwanTaxi : .all }
        } label: { label }
            .accessibilityLabel(direct ? AppText.text("用 Uber 前往 %@", call.localizedName) : phones ? AppText.text("用 55688 前往 %@", call.localizedName)
                                : AppText.text("叫車前往 %@", call.localizedName))
            .contextMenu {
                if direct || phones { Button { calling = .all } label: { Label(AppText.text("其他叫車方式"), systemImage: "ellipsis.circle") } }
            }
            .sheet(item: $calling) { TaxiSheet(call: call, date: date, first: $0) }
    }
}
/// What such a button says: the name of the company it leads to, or that it leads to the choices.
@MainActor var taxiCallTitle: String { TaxiCall.usual == .taiwanTaxi ? "55688" : TaxiCall.uberInstalled ? "Uber" : AppText.text("叫車") }

/// Whom to call, what to show the driver, and driving oneself. A rider who last took 55688 comes in on its page.
private struct TaxiSheet: View {
    enum Page: String, Identifiable { case all, taiwanTaxi; var id: String { rawValue } }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.liveSettings) private var live
    let call: TaxiCall
    let date: Date
    @State private var path: [Page]
    @State private var detent: PresentationDetent
    @State private var showingDriver = false
    /// Looked up again on return from the App Store.
    @State private var installed = TaxiCall.uberInstalled
    @Environment(\.scenePhase) private var scenePhase
    init(call: TaxiCall, date: Date, first: Page) {
        self.call = call; self.date = date
        _path = State(initialValue: first == .all ? [] : [first]); _detent = State(initialValue: first == .all ? .medium : .large)
    }
    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(call.localizedName).liveFont(.title2, weight: .bold).fixedSize(horizontal: false, vertical: true)
                            Text(call.facts(at: date)).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("taxi-facts")
                            if call.away, let start = call.meetingPoint {
                                Label(AppText.text("車會到「%@」接你，不是你現在的位置", start), systemImage: "exclamationmark.circle.fill")
                                    .liveFont(.subheadline, weight: .semibold).foregroundStyle(MapChrome.caution)
                                    .fixedSize(horizontal: false, vertical: true).padding(.top, 4).accessibilityIdentifier("taxi-away")
                            }
                        }
                        // The one that can be had right away stands first.
                        if installed {
                            Button { Haptics.selection(); call.openUber(); dismiss() } label: {
                                Label(call.later ? AppText.text("到 Uber 預約") : AppText.text("用 Uber 叫車"), systemImage: "car.fill").liveFont(.body, weight: .bold).frame(maxWidth: .infinity, minHeight: 50)
                            }.buttonStyle(MapActionStyle(prominent: true)).accessibilityIdentifier("taxi-uber")
                        } else {
                            Button { Haptics.selection(); path = [.taiwanTaxi] } label: {
                                Label(AppText.text("用 55688 叫車"), systemImage: "phone.fill").liveFont(.body, weight: .bold).frame(maxWidth: .infinity, minHeight: 50)
                            }.buttonStyle(MapActionStyle(prominent: true)).accessibilityIdentifier("taxi-55688")
                        }
                    }.padding(.vertical, 6)
                } footer: {
                    Text(!installed ? AppText.text("台灣大車隊，可以打電話或用 App 叫車。") : call.later ? AppText.text("這趟是稍後出發。上車地點與目的地會帶進 Uber，請先在那裡選好時間再叫車。")
                         : AppText.text("上車地點與目的地會帶進 Uber，價格以 Uber 顯示為準。")).sectionNote()
                }
                Section {
                    if installed {
                        TaxiRow(title: AppText.text("台灣大車隊 55688"), detail: AppText.text("打電話或用 App 叫車"), symbol: "phone.fill", id: "taxi-55688", leaves: false) { path = [.taiwanTaxi] }
                    } else {
                        TaxiRow(title: AppText.text("下載 Uber"), detail: AppText.text("裝好後會直接帶入上車地點與目的地"), symbol: "arrow.down.app", id: "taxi-uber") { call.openUber() }
                    }
                    TaxiRow(title: AppText.text("給司機看"), detail: AppText.text("目的地大字卡"), symbol: "text.magnifyingglass", id: "taxi-driver-card", leaves: false) { showingDriver = true }
                    TaxiRow(title: AppText.text("自己開車"), detail: AppText.text("用 Apple 地圖導航"), symbol: "arrow.triangle.turn.up.right.diamond.fill", id: "taxi-drive") {
                        openDriving(call.leg, to: call.localizedName); dismiss()
                    }
                } footer: { Text(AppText.text("車資依當地跳表費率估算，塞車會更高。")).sectionNote() }
            }.contentMargins(.top, 6, for: .scrollContent).navigationTitle(AppText.text("叫車")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(AppText.text("取消")) { dismiss() }.accessibilityIdentifier("taxi-close") } }
                .navigationDestination(for: Page.self) { _ in TaiwanTaxiPage(call: call, date: date) { dismiss() } }
        }.presentationDetents([.medium, .large], selection: $detent)
            .modifier(OpaqueSheet())
            .onChange(of: path) { _, path in detent = path.isEmpty ? .medium : .large }
            .onChange(of: scenePhase) { _, phase in if phase == .active { installed = TaxiCall.uberInstalled } }
            .fullScreenCover(isPresented: $showingDriver) { DriverCard(call: call) }
    }
}

private struct TaxiRow: View {
    @Environment(\.liveSettings) private var live
    let title: String
    let detail: String
    let symbol: String
    let id: String
    var leaves = true
    let action: () -> Void
    var body: some View {
        Button { Haptics.selection(); action() } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol).liveFont(.body, weight: .semibold).foregroundStyle(Color(accentInk: live.appearance.accentColor)).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).liveFont(.body, weight: .semibold).foregroundStyle(Color.primary)
                    Text(detail).liveFont(.footnote).foregroundStyle(MapChrome.secondaryText).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: leaves ? "arrow.up.right" : "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(MapChrome.secondaryText)
            }.frame(minHeight: 48).contentShape(Rectangle())
        }.accessibilityElement(children: .combine).accessibilityIdentifier(id)
    }
}

/// 55688 takes no places from another app. So the page holds what the operator asks for, to be read out while the
/// call goes on, and each line can be copied for the company's own app. Nobody but the rider knows whether a car
/// was found: the trip starts when they say so.
private struct TaiwanTaxiPage: View {
    @Environment(\.liveSettings) private var live
    let call: TaxiCall
    let date: Date
    let done: () -> Void
    @State private var pickupAddress = ""
    @State private var destinationAddress = ""
    @State private var lookedUp = false
    @State private var copied = ""
    @State private var asking = false
    @State private var cannotCall = false
    var body: some View {
        List {
            if asking {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(AppText.text("叫到車了嗎？")).liveFont(.title3, weight: .bold)
                        HStack(spacing: 12) {
                            Button { Haptics.selection(); asking = false } label: { Text(AppText.text("還沒")).frame(maxWidth: .infinity, minHeight: 50) }
                                .buttonStyle(MapActionStyle()).accessibilityIdentifier("taxi-not-yet")
                            Button { call.called(); done() } label: { Text(AppText.text("叫到了")).frame(maxWidth: .infinity, minHeight: 50) }
                                .buttonStyle(MapActionStyle(prominent: true)).accessibilityIdentifier("taxi-got-one")
                        }.liveFont(.body, weight: .semibold)
                    }.padding(.vertical, 6)
                } footer: { Text(AppText.text("按「叫到了」就開始這趟行程。")).sectionNote() }
            }
            Section {
                line(AppText.text("上車處"), pickupName, pickupAddress, id: "taxi-say-pickup")
                line(AppText.text("下車處"), call.name, destinationAddress, id: "taxi-say-destination")
                if let time = call.time { line(AppText.text("時間"), time, "", id: "taxi-say-time") }
            } header: { Text(AppText.text("跟客服這樣說")) } footer: { Text(call.facts(at: date)).monospacedDigit().sectionNote() }
            Section {
                Button { Haptics.selection(); open(TaiwanTaxi.phone) } label: {
                    Label(AppText.text("打給 55688"), systemImage: "phone.fill").liveFont(.body, weight: .bold).frame(maxWidth: .infinity, minHeight: 50)
                }.buttonStyle(MapActionStyle(prominent: !asking)).accessibilityIdentifier("taxi-phone").padding(.vertical, 6).listRowSeparator(.hidden)
                TaxiRow(title: AppText.text("用 55688 App 叫車"), detail: AppText.text("會先複製目的地，到商店頁按「打開」後貼上"), symbol: "doc.on.clipboard", id: "taxi-55688-app") {
                    copy(call.name, destinationAddress, id: "taxi-say-destination"); open(TaiwanTaxi.store)
                }
            } footer: {
                Text(cannotCall ? AppText.text("這台裝置不能打電話，請改用 App。") : AppText.text("接通後按 9 找真人客服。手機撥打每秒 0.1 元，車資以跳表為準。"))
                    .foregroundStyle(cannotCall ? MapChrome.caution : MapChrome.secondaryText).sectionNote()
            }
        }.contentMargins(.top, 6, for: .scrollContent).navigationTitle(AppText.text("台灣大車隊 55688")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { done() } label: { Image(systemName: "xmark").foregroundStyle(Color.primary) }.accessibilityLabel(AppText.text("關閉")).accessibilityIdentifier("taxi-page-close")
                }
            }
            .task { await lookUp() }
    }
    /// Where the phone is has no name of its own: there the address is the place.
    private var pickupName: String { call.fromHere ? "" : call.pickup }

    @ViewBuilder private func line(_ label: String, _ name: String, _ address: String, id: String) -> some View {
        let main = name.isEmpty ? address : name, detail = name.isEmpty || address.isEmpty || address == name ? "" : address
        Button { copy(name, address, id: id) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text(label).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText).frame(minWidth: 48, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    // Chinese whatever the app's language is: it is for the operator.
                    if main.isEmpty {
                        Text(lookedUp ? AppText.text("說出你旁邊的店家或路口") : AppText.text("正在查地址…")).liveFont(.body).foregroundStyle(MapChrome.secondaryText)
                    } else { Text(verbatim: main).liveFont(.title3, weight: .bold).foregroundStyle(Color.primary) }
                    if !detail.isEmpty { Text(verbatim: detail).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText) }
                }.fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if !main.isEmpty {
                    Image(systemName: copied == id ? "checkmark" : "doc.on.doc").liveFont(.subheadline, weight: .semibold)
                        .foregroundStyle(copied == id ? MapChrome.positive : Color(accentInk: live.appearance.accentColor)).contentTransition(.symbolEffect(.replace))
                }
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.disabled(main.isEmpty).accessibilityElement(children: .combine)
            .accessibilityHint(copied == id ? AppText.text("已複製") : AppText.text("點兩下複製")).accessibilityIdentifier(id)
    }
    /// The company's app searches by address and by landmark; an address leaves less to choose from.
    private func copy(_ name: String, _ address: String, id: String) {
        UIPasteboard.general.string = address.isEmpty ? name : address
        Haptics.selection(); withAnimation { copied = id }
    }
    private func open(_ url: URL) {
        func left(_ opened: Bool) {
            if opened { TaxiCall.usual = .taiwanTaxi; asking = call.startsNow }
            if url == TaiwanTaxi.phone { cannotCall = !opened }
        }
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--test-taxi-opened") { left(true); return }
#endif
        UIApplication.shared.open(url) { opened in Task { @MainActor in left(opened) } }
    }
    private func lookUp() async {
        guard !lookedUp else { return }
        destinationAddress = TaiwanTaxi.spoken(call.address)
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--test-taxi-opened") {
            pickupAddress = "臺北市信義區市府路1號"; if destinationAddress.isEmpty { destinationAddress = "臺北市中正區北平西路3號" }
            lookedUp = true; return
        }
#endif
        pickupAddress = await Self.address(of: call.leg.from)
        if destinationAddress.isEmpty { destinationAddress = await Self.address(of: call.leg.to) }
        lookedUp = true
    }
    private static func address(of point: Coordinate) async -> String {
        let location = CLLocation(latitude: point.latitude, longitude: point.longitude)
        guard let place = try? await CLGeocoder().reverseGeocodeLocation(location, preferredLocale: Locale(identifier: "zh_Hant_TW")).first else { return "" }
        return TaiwanTaxi.spoken(city: place.subAdministrativeArea ?? place.administrativeArea, district: place.locality, street: place.thoroughfare, number: place.subThoroughfare)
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

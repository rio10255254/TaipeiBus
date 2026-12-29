import MapKit
import SwiftUI
import TransitCore
import UIKit

/// One ride to call a car for: a whole trip, or the stretch to or from a station.
struct TaxiCall {
    let leg: WalkingLeg
    /// The place as a driver knows it: its Chinese name, whatever language the app is in.
    let name: String
    let localizedName: String
    let address: String
    /// The ride starts where the phone is.
    let fromHere: Bool

    @MainActor init(_ planner: JourneyPlannerModel, option: JourneyOption, index: Int) {
        leg = option.walks[index]
        if option.rides.indices.contains(index) {
            let stop = option.rides[index].boarding
            name = stop.name; localizedName = stop.localizedName; address = leg.stationAccess?.exit.map { "出口 " + $0 } ?? ""
        } else {
            name = planner.destination?.name ?? ""; localizedName = planner.destination?.localizedName ?? AppText.text("目的地")
            address = planner.destination?.address ?? ""
        }
        fromHere = index == 0 && planner.usingLocation
    }
}

/// Opens the ways to get a car. Its look is the caller's.
struct TaxiCallButton<Content: View>: View {
    let call: TaxiCall
    let date: Date
    @ViewBuilder let label: Content
    @State private var calling = false
    var body: some View {
        Button { Haptics.selection(); calling = true } label: { label }
            .accessibilityLabel(AppText.text("叫車前往 %@", call.localizedName))
            .sheet(isPresented: $calling) { TaxiSheet(call: call, date: date) }
    }
}

/// What to show the driver, about how long and how much, and who to call.
private struct TaxiSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.liveSettings) private var live
    let call: TaxiCall
    let date: Date
    private var facts: String {
        let fare = call.leg.taxiFare(at: date)
        return [call.leg.timeLabel, fare.published ? AppText.text("車資約 %@ 元", String(fare.amount)) : nil].compactMap { $0 }.joined(separator: " · ")
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        // Held up to the driver, it has to be read from the front seat.
                        Text(call.name).liveFont(.largeTitle, weight: .bold).fixedSize(horizontal: false, vertical: true)
                        if !call.address.isEmpty {
                            Text(call.address).liveFont(.title3, weight: .medium).fixedSize(horizontal: false, vertical: true)
                        }
                        if live.language == .english, call.localizedName != call.name {
                            Text(call.localizedName).liveFont(.subheadline).foregroundStyle(MapChrome.secondaryText)
                        }
                    }.padding(.vertical, 6).textSelection(.enabled)
                        .accessibilityElement(children: .combine).accessibilityIdentifier("taxi-driver-card")
                } header: { Text(AppText.text("給司機看")) } footer: {
                    Text(facts).monospacedDigit().accessibilityIdentifier("taxi-facts")
                }
                Section {
                    row("Uber", AppText.text("目的地已帶入"), symbol: "car.fill", id: "taxi-uber", action: openUber)
                    row(AppText.text("台灣大車隊"), AppText.text("手機直撥 55688"), symbol: "phone.fill", id: "taxi-phone") { open("tel:55688") }
                    row(AppText.text("自己開車"), AppText.text("用 Apple 地圖導航"), symbol: "arrow.triangle.turn.up.right.diamond.fill", id: "taxi-drive") {
                        openDriving(call.leg, to: call.localizedName); dismiss()
                    }
                } footer: { Text(AppText.text("車資依當地跳表費率估算，塞車會更高；Uber 價格以 Uber 顯示為準。")) }
            }.navigationTitle(AppText.text("叫車")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(AppText.text("取消")) { dismiss() }.accessibilityIdentifier("taxi-close") } }
        }.presentationDetents([.medium, .large])
            .modifier(OpaqueSheet())
    }
    private func row(_ title: String, _ detail: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button { Haptics.selection(); action() } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol).liveFont(.body, weight: .semibold).foregroundStyle(Color(accentInk: live.appearance.accentColor)).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).liveFont(.body, weight: .semibold).foregroundStyle(Color.primary)
                    Text(detail).liveFont(.footnote).foregroundStyle(MapChrome.secondaryText)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(MapChrome.secondaryText)
            }.frame(minHeight: 48).contentShape(Rectangle())
        }.accessibilityElement(children: .combine).accessibilityIdentifier(id)
    }
    /// The app when it is installed, otherwise Uber's page, which offers it.
    private func openUber() {
        guard let link = UberLink.ride(from: call.fromHere ? nil : call.leg.from, to: call.leg.to, name: call.name, address: call.address) else { return }
        UIApplication.shared.open(link.app) { opened in
            if !opened { Task { @MainActor in UIApplication.shared.open(link.web) } }
        }
        dismiss()
    }
    private func open(_ address: String) {
        if let url = URL(string: address) { UIApplication.shared.open(url) }
        dismiss()
    }
}

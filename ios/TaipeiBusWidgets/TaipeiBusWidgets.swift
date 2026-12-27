import ActivityKit
import StoreKit
import SwiftUI
import WidgetKit
import TransitCore

@main
struct TaipeiBusWidgetBundle: WidgetBundle {
    var body: some Widget {
        CommuteWidget()
        RideLiveActivity()
        if #available(iOS 18.0, *) { VoiceChatControl() }
    }
}

private var deviceLanguage: AppLanguage { AppLanguage.deviceDefault(Locale.preferredLanguages) }

// MARK: Saved trips on the Home Screen and Lock Screen

struct CommuteWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CommuteWidget", provider: CommuteProvider()) { entry in
            CommuteWidgetContainer(entry: entry)
        }
        .configurationDisplayName(Text(AppText.text("常用行程", language: deviceLanguage)))
        .description(Text(AppText.text("常用行程的下一班車與出門時間", language: deviceLanguage)))
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline])
    }
}

private struct CommuteWidgetContainer: View {
    @Environment(\.widgetFamily) private var family
    let entry: CommuteEntry
    var body: some View {
        CommuteWidgetView(entry: entry, family: family)
            .containerBackground(for: .widget) { Color(uiColor: .systemBackground) }
            .tint(Brand.accent)
    }
}

struct CommuteProvider: TimelineProvider {
    func placeholder(in context: Context) -> CommuteEntry { Self.sample }

    func getSnapshot(in context: Context, completion: @escaping (CommuteEntry) -> Void) {
        if context.isPreview && SharedStore.commutes()?.commutes.isEmpty != false { completion(Self.sample); return }
        Task { completion(await Self.entries(at: Date()).first ?? Self.sample) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CommuteEntry>) -> Void) {
        Task {
            let now = Date()
            let entries = await Self.entries(at: now)
            // Bus times move; ask the feed again in ten minutes. Metro intervals and locked or
            // empty widgets only need an occasional refresh.
            let first = entries.first
            let live = first.map { !$0.locked && $0.commutes.contains { $0.ride?.metro == false } } ?? false
            // Ask again soon after the next bus is due, since the feed only times that one bus.
            let due = first?.timings.values.compactMap(\.arrival).filter { $0 > now }.min().map { $0.addingTimeInterval(60) }
            let next = live ? min(now.addingTimeInterval(600), due ?? .distantFuture) : now.addingTimeInterval(3600)
            completion(Timeline(entries: entries, policy: .after(max(next, now.addingTimeInterval(120)))))
        }
    }

    static func entries(at now: Date) async -> [CommuteEntry] {
        let payload = SharedStore.commutes()
        let language = payload.flatMap { AppLanguage(rawValue: $0.language) } ?? deviceLanguage
        let commutes = Array((payload?.commutes ?? []).prefix(CommuteWidgetPayload.maximumCommutes))
        guard await ProAccess.entitled(payload) else {
            return [CommuteEntry(date: now, language: language, locked: true, commutes: commutes, timings: [:])]
        }
        let result = await EstimateLookup.timings(for: commutes, now: now)
        // One entry a minute; the last one stays on screen if the system refreshes late, and it
        // is past the stale limit, so it asks for a tap instead of showing an old countdown.
        let minutes = Int(CommuteEntry.staleAfter / 60)
        return (0...minutes).map { minute in
            CommuteEntry(date: now.addingTimeInterval(Double(minute) * 60), language: language, locked: false,
                         commutes: commutes, timings: result.timings, feedFailed: result.failed, fetchedAt: now)
        }
    }

    static var sample: CommuteEntry {
        let sign = RouteSign(text: "307", color: "#1F6FD1", darkInk: false)
        let commute = CommuteWidgetPayload.Commute(id: "sample", title: AppText.text("回家", language: deviceLanguage), symbol: "house.fill",
            destination: "", ride: .init(metro: false, sign: sign, routeKey: "", stopID: "", stopName: AppText.text("上車站", language: deviceLanguage),
                                         toward: "", walkSeconds: 240))
        return CommuteEntry(date: Date(), language: deviceLanguage, locked: false, commutes: [commute],
                            timings: ["sample": CommuteTiming(arrival: Date().addingTimeInterval(720))])
    }
}

/// Pro comes from Apple's verified entitlements, as in the app. The app's last known period end
/// covers a moment when StoreKit has not answered the extension yet.
enum ProAccess {
    static func entitled(_ payload: CommuteWidgetPayload?) async -> Bool {
        for await result in StoreKit.Transaction.currentEntitlements {
            guard case .verified(let transaction) = result, transaction.productType == .autoRenewable,
                  transaction.productID.hasPrefix("com.rio10255254.TaipeiBus.pro."),
                  transaction.revocationDate == nil else { continue }
            if (transaction.expirationDate ?? .distantFuture) > Date() { return true }
        }
        return (payload?.proUntil ?? .distantPast) > Date()
    }
}

/// Reads only the saved stops out of the cities' public arrival files (about 160 KB compressed each),
/// without decoding a whole file into memory-hungry objects.
enum EstimateLookup {
    /// Taipei's first: a New Taipei file is read only for rides Taipei's does not list.
    static let urls = RegionCatalog.shared.sources(.bus).map { $0.feed.appendingPathComponent("GetEstimateTime.gz") }

    static func timings(for commutes: [CommuteWidgetPayload.Commute], now: Date) async -> (timings: [String: CommuteTiming], failed: Bool) {
        var wanted = commutes.compactMap { commute in commute.ride.flatMap { $0.metro || $0.routeKey.isEmpty ? nil : (commute.id, $0) } }
        guard !wanted.isEmpty else { return ([:], false) }
        var timings: [String: CommuteTiming] = [:]
        var failed = false
        for url in urls where !wanted.isEmpty {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
            guard let (raw, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200, let data = inflate(raw),
                  let updated = EstimateScan.updateTime(data), now.timeIntervalSince(updated) < 600 else { failed = true; continue }
            wanted.removeAll { id, ride in
                guard let value = EstimateScan.estimate(in: data, route: ride.routeKey, stop: ride.stopID) else { return false }
                timings[id] = value >= 0 ? CommuteTiming(arrival: updated.addingTimeInterval(Double(value))) : CommuteTiming(status: value)
                return true
            }
        }
        // A file that could not be read matters only if it left a saved ride without a time.
        return (timings, failed && !wanted.isEmpty)
    }

    static func inflate(_ data: Data) -> Data? {
        guard data.starts(with: [0x1f, 0x8b]) else { return data }
        var output: UnsafeMutablePointer<UInt8>?
        var length = 0
        let status = data.withUnsafeBytes { bytes in
            TaipeiBusInflateGzip(bytes.bindMemory(to: UInt8.self).baseAddress, data.count, &output, &length)
        }
        guard status == 0, let output else { return nil }
        defer { TaipeiBusFreeBytes(output) }
        return Data(bytes: output, count: length)
    }

}

// MARK: The trip on the Lock Screen and in the Dynamic Island

struct RideLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RideActivityAttributes.self) { context in
            RideActivityLockView(state: context.state, attributes: context.attributes, stale: context.isStale)
                .widgetURL(URL(string: "taipeibus://journey"))
        } dynamicIsland: { context in
            let state = context.state
            let language = AppLanguage(rawValue: context.attributes.language) ?? .traditionalChinese
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    // Clear of the island's rounded corner, which cut the sign's own corner off.
                    RideActivityBadge(state: state).padding(.leading, 9).padding(.top, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RideCountdownRing(presentation: RideActivityPresentation(state: state, language: language,
                        systemStale: context.isStale), diameter: 46, showsCaption: false).padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    let value = RideActivityPresentation(state: state, language: language, systemStale: context.isStale)
                    // The countdown's meaning moves here so the ring beside the camera stays short.
                    Text((value.alightingSoon ? AppText.text("準備下車", language: language) : value.phaseTitle)
                         + (value.target != nil ? " · " + value.metricCaption : ""))
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    RideActivityDetails(presentation: RideActivityPresentation(state: state, language: language,
                        systemStale: context.isStale), compact: true).padding(.horizontal, 4)
                }
            } compactLeading: {
                RideIslandLeading(presentation: RideActivityPresentation(state: state, language: language,
                    systemStale: context.isStale))
            } compactTrailing: {
                RideIslandTrailing(presentation: RideActivityPresentation(state: state, language: language,
                    systemStale: context.isStale))
            } minimal: {
                RideIslandMinimal(presentation: RideActivityPresentation(state: state, language: language,
                    systemStale: context.isStale))
            }
            .widgetURL(URL(string: "taipeibus://journey"))
            // The only colour iOS lets an activity put around the island: a thin keyline,
            // in the route colour, orange when it is time to alight.
            .keylineTint(rideIslandTint(RideActivityPresentation(state: state, language: language,
                systemStale: context.isStale)))
        }
    }
}

import SwiftUI
import TransitCore
import UserNotifications

/// A trip the rider asked to be told about when it is time to leave.
struct DepartureReminder: Codable, Equatable {
    let optionID: String
    let destination: TravelPlace
    /// Nil for 「目前位置」: wherever the rider is by then.
    let origin: TravelPlace?
    let leave: Date
    let fires: Date
    let arrival: Date?
    /// The first bus, metro or train, as its sign says it.
    let line: String?

    static func == (a: Self, b: Self) -> Bool { a.optionID == b.optionID && a.destination.id == b.destination.id && a.leave == b.leave && a.fires == b.fires }
    func isFor(_ option: String, leaving other: Date) -> Bool { optionID == option && DepartureNotice.same(leave, other) }
}

/// One reminder at a time, kept on this phone only, until its time has passed.
@MainActor
final class DepartureReminders: ObservableObject {
    /// The system's notifications, or a test's.
    struct Notices {
        var allowed: () async -> Bool
        var add: (UNNotificationRequest) -> Void
        var remove: (String) -> Void
        static let system = Notices(allowed: {
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--test-notifications-allowed") { return true }
#endif
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            guard status == .notDetermined else { return status != .denied }
            return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        }, add: { UNUserNotificationCenter.current().add($0) }, remove: { id in
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [id]); center.removeDeliveredNotifications(withIdentifiers: [id])
        })
    }
    static let identifier = "departure-reminder"
    private static let key = "departureReminder"
    @Published private(set) var current: DepartureReminder?
    private let defaults: UserDefaults
    private let notices: Notices

    init(defaults: UserDefaults = .standard, notices: Notices = .system, now: Date = Date()) {
        self.defaults = defaults; self.notices = notices
        current = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(DepartureReminder.self, from: $0) }
        expire(at: now)
    }
    /// False when iOS does not let the app show notifications: a reminder that never comes is not promised.
    func set(_ reminder: DepartureReminder, now: Date = Date()) async -> Bool {
        guard await notices.allowed() else { return false }
        let content = UNMutableNotificationContent()
        let minutes = Int((reminder.leave.timeIntervalSince(reminder.fires) / 60).rounded()), place = reminder.destination.localizedName
        content.title = minutes > 1 ? AppText.text("%@ 分鐘後出發去「%@」", minutes, place) : AppText.text("該出發去「%@」了", place)
        let clock = RailClock.label(reminder.leave, now: reminder.leave)
        content.body = [reminder.line.map { AppText.text("最晚 %@ 出發，搭 %@。", clock, $0) } ?? AppText.text("最晚 %@ 出發。", clock),
                        AppText.text("點一下看最新班次。")].joined(separator: AppLanguage.current == .english ? " " : "")
        content.sound = .default
        content.userInfo = ["departure": "trip"]
        notices.remove(Self.identifier)
        notices.add(UNNotificationRequest(identifier: Self.identifier, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, reminder.fires.timeIntervalSince(now)), repeats: false)))
        current = reminder
        if let data = try? JSONEncoder().encode(reminder) { defaults.set(data, forKey: Self.key) }
        return true
    }
    func cancel() {
        notices.remove(Self.identifier); defaults.removeObject(forKey: Self.key)
        if current != nil { current = nil }
    }
    func expire(at date: Date = Date()) {
        if let current, DepartureNotice.isOver(leave: current.leave, now: date) { cancel() }
    }
    /// The rider is on the way there: nobody needs telling any more.
    func departed(to destination: TravelPlace?) {
        if let current, current.destination.id == destination?.id { cancel() }
    }
}

extension TransitAppModel {
    /// When to set out for a trip that is not for now: half an hour or more at home yet. Nil for one that can start at once.
    func laterDeparture(_ option: JourneyOption, at date: Date = Date()) -> Date? {
        guard !planner.started, let timing = journeyDuration(option, at: date) else { return nil }
        if planner.scheduledDeparture == nil, timing.idleSeconds < TripRanking.shortestHold { return nil }
        return timing.leaveBy(option.rides) ?? timing.referenceDate
    }
    /// False when iOS does not allow notifications.
    func remind(_ option: JourneyOption, leaving leave: Date) async -> Bool {
        guard let destination = planner.destination, let fires = DepartureNotice.fires(leave: leave, now: Date()) else { return true }
        let timing = journeyDuration(option, at: Date())
        let arrival = timing.flatMap { $0.unknownWaits > 0 ? nil : $0.referenceDate.addingTimeInterval($0.totalSeconds) }
        let set = await departures.set(DepartureReminder(optionID: option.id, destination: destination, origin: planner.usingLocation ? nil : planner.origin,
                                                         leave: leave, fires: fires, arrival: arrival, line: option.rides.first?.route.localizedName))
        // The alighting reminder asks the same permission.
        _ = await alightReminder.refreshPermission()
        return set
    }
    /// From its notice or from the map: the same trip, planned anew with what is known now.
    func openDepartureReminder() {
        guard let reminder = departures.current else { pendingDepartureReminder = false; return }
        guard !metadata.routes.isEmpty else { pendingDepartureReminder = true; return }
        pendingDepartureReminder = false
        guard !planner.started else { return }
        planner.finish(); clearWalkingMap(); clearSelection()
        activeSavedJourneyID = nil; tripPreference = nil; applyPersonalPreferences()
        // Hours before its time the trip is looked at as it will be then.
        if reminder.leave.timeIntervalSinceNow > 1_800 { planner.schedule(reminder.leave) }
        previewTrip(from: reminder.origin, to: reminder.destination)
        showSavedJourneyRequested = true
    }
}

/// In the place of 「出發」 for a trip that is not for now: tells when it will remind, and once set, takes it back.
struct DepartureReminderButton: View {
    @ObservedObject var model: TransitAppModel
    @ObservedObject var reminders: DepartureReminders
    let option: JourneyOption
    let leave: Date
    /// Across the page of steps, rather than beside the route on its card.
    var wide = false
    @State private var blocked = false

    private var current: DepartureReminder? { reminders.current.flatMap { $0.isFor(option.id, leaving: leave) ? $0 : nil } }
    private var fires: Date? { current?.fires ?? DepartureNotice.fires(leave: leave, now: Date()) }
    /// Looked at until its time had come: now it is planned for now, with live times.
    private var due: Bool { DepartureNotice.fires(leave: leave, now: Date()) == nil }
    private var symbol: String { due ? "clock.arrow.circlepath" : current == nil ? "bell" : "bell.fill" }
    private var title: String {
        if due { return AppText.text("現在出發") }
        let clock = RailClock.label(fires ?? leave)
        return current == nil ? AppText.text("%@ 提醒我出發", clock) : AppText.text("%@ 會提醒你", clock)
    }
    private func press() {
        if due { Haptics.selection(); model.setJourneyDeparture(nil); return }
        if current != nil { Haptics.toggle(false); reminders.cancel(); return }
        Haptics.toggle(true)
        Task { blocked = await !model.remind(option, leaving: leave) }
    }
    var body: some View {
        let set = current != nil
        Group {
            if wide {
                Button(action: press) {
                    Label(title, systemImage: symbol).symbolSwap(symbol).liveFont(.body, weight: .bold)
                        .lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity, minHeight: 52)
                }.buttonStyle(MapActionStyle(prominent: !set)).accessibilityIdentifier("journey-remind")
            } else {
                Button(action: press) {
                    VStack(spacing: 3) {
                        Image(systemName: symbol).symbolSwap(symbol).liveFont(.body, weight: .semibold)
                        // The clock alone: 「明天」 is in the line that says when to leave.
                        Text(due ? title : set ? RailClock.label(fires ?? leave, now: fires ?? leave) : AppText.text("提醒我")).liveFont(.footnote, weight: .bold)
                            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    }.padding(.horizontal, 3)
                }.buttonStyle(MapTileStyle(prominent: !set)).accessibilityIdentifier("journey-remind-" + option.id)
            }
        }
        .disabled(!option.verified || option.walkIssue != nil || model.planner.unavailableBoarding(option) != nil)
        .accessibilityLabel(title).accessibilityHint(set ? AppText.text("再按一次取消提醒") : "").accessibilityAddTraits(set ? .isSelected : [])
        .alert(AppText.text("通知未開啟"), isPresented: $blocked) {
            Button(AppText.text("取消"), role: .cancel) {}
            Button(AppText.text("開啟設定")) { model.openAppSettings() }
        } message: { Text(AppText.text("在「設定」允許「一路」的通知，才能提醒你出發。")) }
    }
}

/// On the map while a reminder waits: where to and when, one tap from the trip itself.
struct DepartureReminderCard: View {
    @Environment(\.liveSettings) private var live
    let reminder: DepartureReminder
    let open: () -> Void
    let cancel: () -> Void
    var body: some View {
        HStack(spacing: 0) {
            Button { Haptics.selection(); open() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bell.fill").liveFont(.caption, weight: .semibold).foregroundStyle(.white)
                        .frame(width: 28, height: 28).background(Circle().fill(Color(accentFill: live.appearance.accentColor)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AppText.text("往 %@", reminder.destination.localizedName)).liveFont(.subheadline, weight: .semibold).lineLimit(1)
                        Text([AppText.text("最晚 %@ 出發", RailClock.label(reminder.leave)), reminder.line].compactMap { $0 }.joined(separator: " · "))
                            .liveFont(.footnote).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                    }
                    Spacer(minLength: 0)
                }.padding(.leading, 10).padding(.vertical, 8 * CGFloat(live.appearance.spacingScale)).frame(minHeight: 52).contentShape(Rectangle())
            }.buttonStyle(PhonePressStyle()).foregroundStyle(.primary)
                .accessibilityElement(children: .combine).accessibilityHint(AppText.text("點一下看最新班次。")).accessibilityIdentifier("departure-reminder")
            Button { Haptics.toggle(false); cancel() } label: { CloseGlyph() }.buttonStyle(.plain)
                .accessibilityLabel(AppText.text("取消出發提醒")).accessibilityIdentifier("departure-reminder-cancel")
        }.phoneGlass(in: live.shape(.panel))
    }
}

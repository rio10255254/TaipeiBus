import Foundation

/// When to tell a rider that it is time to leave, for a trip that is not for now: the first bus of the morning, a train
/// hours from now, or a time of their own.
public enum DepartureNotice {
    /// Time to find the keys and to look once more at the live times.
    public static let lead: TimeInterval = 600

    /// Nil when it is time to go anyway. With little time left the notice comes at the departure itself.
    public static func fires(leave: Date, now: Date) -> Date? {
        let left = leave.timeIntervalSince(now)
        guard left >= 180 else { return nil }
        return left >= lead + 300 ? leave.addingTimeInterval(-lead) : leave
    }
    /// Live times move a departure by some minutes; it is still the trip the notice was set for.
    public static func same(_ leave: Date, _ other: Date) -> Bool { abs(leave.timeIntervalSince(other)) < 900 }
    /// Shown on the map until shortly after its time, and kept an hour for who opens the notice late.
    public static func shows(leave: Date, now: Date) -> Bool { now.timeIntervalSince(leave) < lead }
    public static func isOver(leave: Date, now: Date) -> Bool { now.timeIntervalSince(leave) >= 3_600 }
}

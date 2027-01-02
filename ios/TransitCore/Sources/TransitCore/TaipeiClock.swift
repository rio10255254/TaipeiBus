import Foundation

/// Taiwan's clock, worked out by arithmetic. It has been eight hours ahead of UTC without summer time since 1980, and
/// planning one trip asks for the hour hundreds of thousands of times from several threads: a `Calendar` answers each
/// behind one lock.
enum TaipeiClock {
    private static let day = 86_400.0
    private static func local(_ date: Date) -> Double { date.timeIntervalSince1970.rounded(.down) + 28_800 }
    /// Whole days since 1 January 1970.
    static func dayNumber(_ date: Date) -> Int { Int((local(date) / day).rounded(.down)) }
    /// Whole seconds since midnight.
    static func seconds(_ date: Date) -> Double { let value = local(date); return value - (value / day).rounded(.down) * day }
    static func hour(_ date: Date) -> Int { Int(seconds(date) / 3_600) }
    /// Sunday is 0.
    static func weekday(_ date: Date) -> Int { ((dayNumber(date) + 4) % 7 + 7) % 7 }
    static func midnight(_ date: Date) -> Date { Date(timeIntervalSince1970: Double(dayNumber(date)) * day - 28_800) }
}

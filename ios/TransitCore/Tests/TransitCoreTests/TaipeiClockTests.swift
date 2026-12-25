import XCTest
@testable import TransitCore

final class TaipeiClockTests: XCTestCase {
    func testAgreesWithTheCalendar() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "Asia/Taipei")!
        let start = ISO8601DateFormatter().date(from: "2026-02-27T15:59:59Z")!
        for step in 0..<3_000 {
            let date = start.addingTimeInterval(Double(step) * 7_213.37)
            let parts = calendar.dateComponents([.weekday, .hour, .minute, .second], from: date)
            XCTAssertEqual(TaipeiClock.hour(date), parts.hour!); XCTAssertEqual(TaipeiClock.weekday(date), parts.weekday! - 1)
            XCTAssertEqual(TaipeiClock.seconds(date), Double(parts.hour! * 3_600 + parts.minute! * 60 + parts.second!))
            XCTAssertEqual(TaipeiClock.midnight(date), calendar.startOfDay(for: date))
        }
    }
}

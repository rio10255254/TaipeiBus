import XCTest
@testable import TransitCore

final class EstimateCountdownTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    func testPublishedSecondsCountDownFromSourceTimeWithoutAnotherDownload() {
        let feed = EstimateFeed(seconds: ["route:stop": 194], updatedAt: now)
        XCTAssertEqual(feed.value(routeID: "route", stopID: "stop", at: now), 194)
        XCTAssertEqual(feed.value(routeID: "route", stopID: "stop", at: now.addingTimeInterval(35)), 159)
        XCTAssertEqual(EstimateFeed.label(feed.value(routeID: "route", stopID: "stop", at: now.addingTimeInterval(35))), "2 分鐘")
    }
    func testSameFeedDownloadCannotResetTheCountdown() {
        let first = EstimateFeed(seconds: ["route:stop": 150], updatedAt: now)
        let repeated = EstimateFeed(seconds: first.seconds, updatedAt: first.updatedAt)
        XCTAssertEqual(repeated.value(routeID: "route", stopID: "stop", at: now.addingTimeInterval(45)), 105)
        XCTAssertEqual(EstimateFeed.label(121), "2 分鐘")
        XCTAssertEqual(EstimateFeed.label(119), "1 分鐘")
    }
    func testStatusCodesAndExpiredOrFailedEstimatesStayUnavailable() {
        let feed = EstimateFeed(seconds: ["route:stop": -3], updatedAt: now)
        XCTAssertEqual(feed.value(routeID: "route", stopID: "stop", at: now.addingTimeInterval(90)), -3)
        XCTAssertNil(feed.value(routeID: "route", stopID: "stop", at: now.addingTimeInterval(121)))
        XCTAssertNil(EstimateFeed(seconds: ["route:stop": 100], updatedAt: now, error: "offline").value(routeID: "route", stopID: "stop", at: now))
    }
    func testReachedZeroMeansDueSoonAndFutureClockDoesNotIncreaseWait() {
        let feed = EstimateFeed(seconds: ["route:stop": 20], updatedAt: now)
        XCTAssertEqual(feed.value(routeID: "route", stopID: "stop", at: now.addingTimeInterval(50)), 0)
        XCTAssertEqual(EstimateFeed.label(0), "1 分鐘內")
        XCTAssertEqual(feed.value(routeID: "route", stopID: "stop", at: now.addingTimeInterval(-10)), 20)
    }
    func testAWaitOfAnHourOrMoreIsATimeOfDay() {
        // 16:00 in Taiwan.
        XCTAssertEqual(EstimateFeed.label(3_599, at: now), "59 分鐘")
        XCTAssertEqual(EstimateFeed.label(3_600, at: now), "17:00")
        XCTAssertEqual(EstimateFeed.label(9_700, at: now), "18:41")
        let official = BoardingTime.wait(official: 9_700, readyAt: 0, buffer: 0)
        XCTAssertEqual(official.arrivalLabel(readyAt: 0, at: now), "18:41")
        let seen = BoardingTime.wait(official: nil, readyAt: 0, buffer: 0, departures: [.init(seconds: 9_700, spread: 30)])
        XCTAssertEqual(seen.arrivalLabel(readyAt: 0, at: now), "約 18:41")
        XCTAssertEqual(seen.label, "候車約 2 小時 42 分")
    }

    func testAStepOfTheTripTellsOneWaitingTime() {
        let wide = BoardingTime.wait(official: nil, readyAt: 0, buffer: 0, departures: [.init(seconds: 1_500, spread: 900)])
        XCTAssertEqual(wide.label, "候車約 10–40 分")
        XCTAssertEqual(wide.expectedLabel, "候車約 25 分")
    }
}

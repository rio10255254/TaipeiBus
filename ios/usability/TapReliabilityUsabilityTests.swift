import XCTest

/// Every tap on a control must act. One tap at a time and never a retry: other journeys tap again when
/// a control did not answer, which is what a rider does too, and which hides how often it happens.
final class TapReliabilityUsabilityTests: JourneyUsabilityTestBase {
    private let city = ["--test-tap-log", "--test-map-controls", "--city-fleet-fixture", "--usability-fixture"]
    private let dock = ["--test-tap-log", "--test-map-controls", "--preview-boarding-fixture", "--preview-cooperated-fixture",
                        "--preview-onboard-time-fixture", "--usability-fixture"]
    private var missed: [String] = []
    private var taps = 0

    override func setUpWithError() throws { continueAfterFailure = true; missed = []; taps = 0 }

    private func log() -> [String: Any] {
        guard let data = app.staticTexts["touch-log"].label.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return value
    }
    /// Taps once and keeps the touch's log when no action followed it.
    private func tap(_ element: XCUIElement, _ name: String) {
        let before = log()["touches"] as? Int ?? 0, acted = log()["actions"] as? Int ?? 0
        element.tap(); taps += 1
        let deadline = Date().addingTimeInterval(6)
        var after = log()
        while (after["touches"] as? Int ?? 0) <= before, Date() < deadline { usleep(200_000); after = log() }
        guard (after["actions"] as? Int ?? 0) <= acted else { return }
        let entries = after["entries"] as? [String] ?? []
        missed.append(name)
        print("TAP_MISSED \(name) touches \(before)->\(after["touches"] ?? "?")\n  " + entries.suffix(14).joined(separator: "\n  "))
        capture("missed-" + name)
    }
    private func finish(_ name: String) {
        print("TAP_RELIABILITY \(name) taps=\(taps) missed=\(missed.count)")
        print("TAP_SAMPLE \(name)\n  " + (log()["entries"] as? [String] ?? []).suffix(12).joined(separator: "\n  "))
        XCTAssertEqual(missed, [], "Taps that lit the control but did nothing")
    }
    private func toggleCity(_ name: String, _ arguments: [String], count: Int = 24) {
        launch(arguments)
        let toggle = app.buttons["city-fleet-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 90))
        for index in 0..<count { tap(toggle, "\(name)-\(index)") }
        finish(name)
    }

    func testCityToggle() { toggleCity("city", city) }
    func testCityToggleWithStaticGlass() { toggleCity("city-static-glass", city + ["--test-static-glass"]) }
    func testFollowButtons() {
        launch(dock)
        XCTAssertTrue(button("boarding-vehicle-TEST-01").waitForExistence(timeout: 90))
        for index in 0..<24 {
            let row = button("boarding-vehicle-TEST-0\(index % 2 + 1)")
            guard row.exists else { break }
            tap(row, "follow-\(index)")
        }
        finish("follow")
    }
    /// The moment thousands of buses arrive, which is when a tap on the city button was once lost.
    private func tapAsTheFleetArrives(_ name: String, _ arguments: [String], buses: Int) {
        for index in 0..<6 {
            launch(arguments)
            let toggle = app.buttons["city-fleet-toggle"], state = app.staticTexts["map-camera-state"]
            let arrived = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard state.exists, let data = state.label.data(using: .utf8),
                      let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
                return (value["fleetInput"] as? Int ?? 0) >= buses
            }, object: nil)
            guard XCTWaiter.wait(for: [arrived], timeout: 100) == .completed else { XCTFail("No fleet arrived"); break }
            tap(toggle, "\(name)-\(index)")
        }
        finish(name)
    }
    func testCityToggleAsTheFixtureFleetArrives() { tapAsTheFleetArrives("arriving", city, buses: 2_500) }
    func testCityToggleAsTheRealFleetArrives() {
        tapAsTheFleetArrives("arriving-live", ["--test-tap-log", "--test-map-controls"], buses: 300)
    }
    /// The first touch lands while the app is still settling in.
    func testFirstTapAfterLaunch() {
        for index in 0..<5 {
            launch(city)
            let toggle = app.buttons["city-fleet-toggle"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 90)); tap(toggle, "first-city-\(index)")
            launch(dock)
            let row = button("boarding-vehicle-TEST-01")
            XCTAssertTrue(row.waitForExistence(timeout: 90)); tap(row, "first-follow-\(index)")
        }
        finish("first")
    }
}

import XCTest

/// Trips by 高鐵 and 台鐵 from the published timetable, in the app itself.
final class RailUsabilityTests: JourneyUsabilityTestBase {
    private let taipei101 = "台北101,25.0340,121.5645", pier2 = "駁二藝術特區,22.6203,120.2817", hualien = "花蓮文創園區,23.9757,121.6062"
    private func state() -> [String: Any] {
        guard let data = app.staticTexts["journey-timing-state"].label.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return value
    }
    private var options: [[String: Any]] { state()["options"] as? [[String: Any]] ?? [] }
    private func plan(_ from: String, _ to: String, depart: Int = 9, extra: [String] = []) {
        launch(["--test-map-controls", "--test-journey-selection", "--preview-trip", from + ";" + to, "--preview-depart", String(depart)] + extra)
        XCTAssertTrue(app.staticTexts["journey-timing-state"].waitForExistence(timeout: 60))
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let state = self.state()
            return state["planning"] as? Bool == false && state["checking"] as? Bool == false &&
                (!self.options.isEmpty || !(state["message"] as? String ?? "").isEmpty)
        }, object: nil)
        let done = XCTWaiter.wait(for: [settled], timeout: 150) == .completed
        print("RAIL_STATE \(state())")
        XCTAssertTrue(done, "The trip is planned")
        let card = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-preview-duration-")).firstMatch
        XCTAssertTrue(card.isHittable, "The travel time stays inside its card")
    }
    private func modes(_ option: [String: Any]) -> [String] { option["modes"] as? [String] ?? [] }

    func testTaipeiToKaohsiungByHighSpeedRail() {
        plan(taipei101, pier2)
        capture("rail-kaohsiung-card")
        XCTAssertTrue(modes(options.first ?? [:]).contains("train"), "A trip between cities goes by train")
        XCTAssertTrue(modes(options.first ?? [:]).contains("metro"), "The metro takes the rider to and from it")
        XCTAssertTrue(options.allSatisfy { $0["verified"] as? Bool == true })
        button("journey-all-options").tap()
        XCTAssertTrue(app.navigationBars["路線"].waitForExistence(timeout: 10))
        capture("rail-kaohsiung-options")
        firstOption.tap()
        openSteps()
        capture("rail-kaohsiung-steps")
        app.swipeUp()
        capture("rail-kaohsiung-steps-train")
        let choices = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "train-choice-"))
        XCTAssertGreaterThanOrEqual(choices.count, 2, "The next trains are one tap away")
        let before = state()["selected"] as? String ?? ""
        choices.element(boundBy: 1).tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.state()["selected"] as? String != before }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 10), .completed, "A tap takes the later train")
        capture("rail-kaohsiung-later-train")
        app.swipeUp()
        capture("rail-kaohsiung-steps-end")
    }
    func testTaipeiToHualienByExpress() {
        plan(taipei101, hualien)
        capture("rail-hualien-card")
        XCTAssertTrue(modes(options.first ?? [:]).contains("train"))
    }
    func testKaohsiungAndTaichungMetroTrips() {
        plan("左營站,22.6874,120.3075", pier2)
        capture("rail-kaohsiung-metro-card")
        XCTAssertTrue(options.contains { Set(self.modes($0)) == ["metro"] }, "Two metro lines go straight there")
        XCTAssertTrue(options.contains { self.modes($0).contains("metro") })
        openSteps(); capture("rail-kaohsiung-metro-steps")
        app.terminate()
        plan("台中高鐵站,24.1122,120.6158", "台中市政府,24.1618,120.6469")
        capture("rail-taichung-metro-card")
        XCTAssertTrue(options.contains { self.modes($0).contains("metro") })
    }
    func testStationBoardsAndTheRailwayOnTheMap() {
        launch(["--test-map-controls", "--preview-station", "rail:THSR:1040"])
        // The station is chosen after the first live poll, which takes up to a minute on a busy machine.
        let expand = app.buttons["map-station-expand"]
        XCTAssertTrue(expand.waitForExistence(timeout: 120)); sleep(4)
        capture("rail-map-taichung")
        expand.tap()
        if app.buttons["map-station-details"].waitForExistence(timeout: 5) { app.buttons["map-station-details"].tap() }
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "rail-departure-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 40), "The station lists its next trains")
        capture("rail-station-board")
        app.terminate()
        launch(["--test-map-controls"])
        zoomOut(to: 8); capture("rail-map-taiwan")
        app.terminate()
        launch(["--test-map-controls", "--preview-station", "metro:KRTC:R10"])
        XCTAssertTrue(app.buttons["map-station-expand"].waitForExistence(timeout: 120)); sleep(3)
        zoomOut(to: 12.5); capture("rail-map-kaohsiung-metro")
    }
    /// Pinches until the map is as far out as asked; the first pinches may meet a map still finding its place.
    private func zoomOut(to zoom: Double) {
        func now() -> Double {
            guard let data = app.staticTexts["map-camera-state"].label.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 99 }
            return value["zoom"] as? Double ?? 99
        }
        XCTAssertTrue(app.staticTexts["map-camera-state"].waitForExistence(timeout: 60)); sleep(8)
        let map = app.descendants(matching: .any).matching(identifier: "native-map").firstMatch
        for _ in 0..<12 where now() > zoom { map.pinch(withScale: now() - zoom > 3 ? 0.12 : 0.45, velocity: -2); sleep(2) }
        XCTAssertLessThanOrEqual(now(), zoom); sleep(6)
    }
    private func openSteps() {
        let steps = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-steps-")).firstMatch
        XCTAssertTrue(steps.waitForExistence(timeout: 15)); steps.tap()
        XCTAssertTrue(app.staticTexts["journey-destination-title"].waitForExistence(timeout: 10))
    }
}

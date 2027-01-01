import XCTest

final class MetroUsabilityTests: JourneyUsabilityTestBase {
    var nativeMap: XCUIElement { app.descendants(matching: .any).matching(identifier: "native-map").firstMatch }
    func camera() -> [String: Any] {
        let probe = app.staticTexts["map-camera-state"]
        guard let bytes = (probe.exists ? probe.label : nativeMap.value as? String ?? "").data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [:] }
        return value
    }
    func waitCamera(_ description: String, timeout: TimeInterval = 20, _ condition: @escaping ([String: Any]) -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition(self.camera()) }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed, description + ": " + String(describing: camera()))
    }
    func ready() {
        XCTAssertTrue(app.buttons["journey-board"].waitForExistence(timeout:100))
    }
    func testFreeTierShowsLiveTrainsAsADailyTrial() {
        launch(["--preview-metro-fixture", "--usability-fixture", "--test-map-controls", "--free-tier-check"]); ready()
        let chip = app.buttons["live-trains-trial"]
        XCTAssertTrue(chip.waitForExistence(timeout: 20), "A free rider sees how to look at live trains")
        XCTAssertTrue(chip.label.contains("今日剩"))
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "map-metro-train-label").firstMatch.exists,
                       "Live train positions are not shown before the trial starts")
        capture("pro-free-live-trains-locked")
        chip.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "map-metro-train-label").firstMatch.waitForExistence(timeout: 15))
        // While it runs it is a note, not a button.
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "live-trains-trial").firstMatch.label.contains("分"))
        capture("pro-free-live-trains-trial")
    }
    func testMetroUsesExistingBoardingOnboardAndExitFlow() {
        launch(["--preview-metro-fixture", "--usability-fixture", "--test-map-controls"]); ready()
        waitCamera("Official metro geometry must be installed") { ($0["metroStations"] as? Int ?? 0) >= 148 }
        capture("metro-01-waiting")
        let board = app.buttons["journey-board"]
        XCTAssertTrue(board.waitForExistence(timeout: 10)); board.tap()
        let summary = app.descendants(matching: .any).matching(identifier:"metro-onboard-summary").firstMatch
        // A tap while the panel is still settling can be dropped; the rider would simply tap again.
        if !summary.waitForExistence(timeout: 5), board.exists, board.isHittable { board.tap() }
        XCTAssertTrue(summary.waitForExistence(timeout:10))
        capture("metro-02-onboard")
        XCTAssertFalse(app.staticTexts["選擇車牌即可看沿途時間"].exists)
        XCTAssertFalse(app.buttons["journey-onboard-vehicle"].exists)
        app.buttons["journey-alight"].tap()
        XCTAssertTrue(app.buttons["journey-arrive"].waitForExistence(timeout:10))
        capture("metro-06-exit")
    }
    func testMetroTrainIsThreeDimensionalAndMapZoomRemainsResponsive() {
        launch(["--preview-metro-fixture", "--usability-fixture", "--test-map-controls", "--test-open-map"]); ready()
        waitCamera("Metro train geometry is rendered") { ($0["trainModels"] as? Int ?? 0) >= 1 }
        let follow = app.buttons["metro-track-arrival-QA-TRAIN-01"]
        XCTAssertTrue(follow.waitForExistence(timeout:10)); follow.tap()
        // The simulator draws the 3D chase without a GPU; each accessibility read of the state can take
        // many seconds while it does, so the flight to street scale gets a longer window here.
        waitCamera("Following the train reaches street scale", timeout: 60) { ($0["zoom"] as? Double ?? 0) > 16 && ($0["pitch"] as? Double ?? 0) > 45 }
        capture("metro-07-train-closeup")
        XCTAssertGreaterThanOrEqual(camera()["trainModels"] as? Int ?? 0,1)
        let beforeZoom = camera()["zoom"] as? Double ?? 0
        nativeMap.pinch(withScale: 3, velocity: 1)
        waitCamera("Train zoom must respond to the pinch") { ($0["zoom"] as? Double ?? 0) > beforeZoom + 0.8 }
        XCTAssertTrue(follow.label.contains("追蹤中"), "A closer look keeps following the train: " + follow.label)
        capture("metro-03-train-map")
        XCTAssertLessThan(camera()["trainEncodeMs"] as? Double ?? .infinity, 16)
        let closest = camera()["zoom"] as? Double ?? 0
        // Both fingers on open map: with one of them on the trip's panel it is a drag, which lets go of the train.
        app.descendants(matching: .any)["open-map"].pinch(withScale: 0.3, velocity: -1)
        waitCamera("Can return from train zoom") { ($0["zoom"] as? Double ?? .infinity) < closest - 0.8 }
        XCTAssertEqual(camera()["mapWasMoved"] as? Bool, false, "Looking from farther away is no drag")
        XCTAssertGreaterThanOrEqual(camera()["metroLines"] as? Int ?? 0, 16)
        capture("metro-04-overview")
    }
    func testStationExitsAreTheirSignsOnTheMapAndInTheList() {
        launch(["--preview-station", "metro:TRTC:R13", "--test-map-controls"])
        let expand = app.buttons["map-station-expand"]
        XCTAssertTrue(expand.waitForExistence(timeout: 100))
        waitCamera("The station is framed", timeout: 60) { ($0["cameraMoving"] as? Bool) == false && ($0["zoom"] as? Double ?? 0) > 14 }
        capture("metro-08-station-map")
        nativeMap.pinch(withScale: 2.2, velocity: 1)
        waitCamera("Street scale shows the exit signs") { ($0["zoom"] as? Double ?? 0) > 16.5 }
        capture("metro-09-exit-signs-on-map")
        expand.tap()
        let details = app.buttons["map-station-details"]
        if !details.waitForExistence(timeout: 3) { expand.tap() }
        XCTAssertTrue(details.waitForExistence(timeout: 5)); details.tap()
        let close = app.buttons["transit-details-close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: 200, dy: close.frame.minY - 24)).press(forDuration: 0.15,
            thenDragTo: origin.withOffset(CGVector(dx: 200, dy: 100)))
        let sign = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "民權西路站出口10")).firstMatch
        for _ in 0..<4 where !(sign.exists && sign.isHittable) { app.swipeUp() }
        XCTAssertTrue(sign.exists, "Every exit keeps its full name for VoiceOver")
        capture("metro-10-exit-signs-in-list")
    }
    func testEnglishMetroRetainsChineseStationNames() {
        launch(["--preview-metro-fixture", "--usability-fixture", "--test-map-controls", "--test-language", "en"]); ready()
        waitCamera("Metro appears in English") { ($0["metroStations"] as? Int ?? 0) >= 148 }
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@", "Neihu")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@", "內湖")).firstMatch.exists)
        capture("metro-05-english")
    }
    func testRoutePreviewAndBackNeverStartNavigation() {
        launch(["--preview-metro-fixture", "--preview-route-only", "--usability-fixture", "--test-map-controls", "--test-journey-selection"])
        XCTAssertTrue(app.buttons["journey-all-options"].waitForExistence(timeout:100))
        func started() -> Bool? {
            guard let data = app.staticTexts["journey-timing-state"].label.data(using:.utf8),
                  let state = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return nil }
            return state["started"] as? Bool
        }
        XCTAssertEqual(started(),false)
        XCTAssertFalse(app.buttons["journey-board"].exists)
        XCTAssertFalse(app.buttons["返回地圖"].exists)
        XCTAssertFalse(app.buttons["journey-options"].exists,"A preview has one route menu")
        let steps = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@", "journey-steps-")).firstMatch
        XCTAssertTrue(steps.isHittable)
        waitCamera("The route fills the visible map without crossing the sheet") { state in
            guard let frame = state["routeFraming"] as? [String:Any] else { return false }
            return state["cameraMoving"] as? Bool == false && frame["inside"] as? Bool == true &&
                max(frame["widthUsage"] as? Double ?? 0,frame["heightUsage"] as? Double ?? 0) > 0.72
        }
        capture("preview-01-single-route-menu")
        XCTAssertTrue(tapMiddle(steps.identifier, leadsTo: "journey-start-navigation"), app.staticTexts["touch-log"].label)
        XCTAssertEqual(started(),false)
        capture("preview-02-selected-steps")
        app.buttons["journey-back"].tap()
        XCTAssertTrue(app.buttons["journey-all-options"].waitForExistence(timeout:10))
        XCTAssertEqual(started(),false)
        XCTAssertFalse(app.buttons["返回地圖"].exists)
        steps.tap()
        XCTAssertTrue(app.buttons["journey-in-app-walk-0"].waitForExistence(timeout:10))
        app.buttons["journey-in-app-walk-0"].tap()
        XCTAssertTrue(app.buttons["journey-all-options"].waitForExistence(timeout:10))
        XCTAssertEqual(started(),false,"Viewing a walking segment stays in the same route menu")
        capture("preview-03-walking-with-route-menu")
        app.buttons["journey-all-options"].tap()
        let row = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@", "journey-option-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:10)); row.tap()
        XCTAssertTrue(app.buttons["journey-all-options"].waitForExistence(timeout:10))
        XCTAssertFalse(app.buttons["journey-start-navigation"].exists,"Choosing from the list returns to map preview")
        let go = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@", "journey-go-")).firstMatch
        XCTAssertTrue(go.isHittable); go.tap()
        XCTAssertTrue(app.buttons["journey-board"].waitForExistence(timeout:10))
        XCTAssertEqual(started(),true)
        capture("preview-04-explicitly-started")
    }

}

class JourneyUsabilityTestBase: XCTestCase {
    let app = XCUIApplication(bundleIdentifier: "com.example.TaipeiBus")
    override func setUpWithError() throws { continueAfterFailure = false }
    override func tearDownWithError() throws { capture("test-final-state") }
    func launch(_ args: [String] = []) {
        let english = args.firstIndex(of: "--test-language").map { args.indices.contains($0 + 1) && args[$0 + 1] == "en" } ?? false
        let language = args.contains("--test-language") || args.contains("--persist-language-preference") ? [] : ["--test-language", "zh-Hant"]
        app.launchArguments = ["-AppleLanguages", english ? "(en)" : "(zh-Hant)", "-AppleLocale", english ? "en_TW" : "zh_TW"] + language + args
        // A tap that lights a control and does nothing is rare; keeping every touch means the next one can
        // be explained from the final state. Not while measuring motion, which the log would add to.
        if !(self is MotionPerformanceUsabilityTests), !args.contains("--test-tap-log") { app.launchArguments.append("--test-tap-log") }
        app.launch()
    }
    func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
        if app.state == .runningForeground {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = name + "-elements"; tree.lifetime = .keepAlways; add(tree)
        }
    }
    func button(_ id: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format:"identifier == %@ OR label == %@",id,id)).firstMatch
    }
    /// Taps the middle of a control and waits for what it leads to. A tap is given again only when the touch
    /// log proves the simulator itself withdrew it: a cancellation stamped before the touch had even reached
    /// the app, or the very first touch after the launch cancelled where it would have been lifted. All sixteen
    /// cancellations on record were first touches, on every kind of view, the bare map included. Any other
    /// touch the app received and did not act on still fails.
    func tapMiddle(_ id: String, leadsTo next: String, timeout: TimeInterval = 10) -> Bool {
        tapMiddle(id, shows: button(next), timeout: timeout)
    }
    func tapMiddle(_ id: String, shows next: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        tapMiddle(id) { next.waitForExistence(timeout: timeout) }
    }
    /// What is seldom needed on a trip waits behind one button of the card: back to waiting, and ending it.
    func chooseInTripMenu(_ item: String, file: StaticString = #filePath, line: UInt = #line) {
        let choice = button(item)
        button("journey-more").tap()
        // A tap while the card is still settling can be dropped; the rider would press again.
        if !choice.waitForExistence(timeout: 5) { capture("trip-menu-first-tap-missed"); button("journey-more").tap() }
        XCTAssertTrue(choice.waitForExistence(timeout: 5), "The trip's menu offers " + item, file: file, line: line)
        choice.tap()
    }
    /// The same for a control that takes something away: `gone` waits for that.
    func tapMiddle(_ id: String, dismisses gone: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        tapMiddle(id) { gone.waitForNonExistence(timeout: timeout) }
    }
    private func tapMiddle(_ id: String, answered: () -> Bool) -> Bool {
        let middle = CGVector(dx: 0.5, dy: 0.5)
        button(id).coordinate(withNormalizedOffset: middle).tap()
        if answered() { return true }
        guard touchWithdrawnBeforeArrival() else { return false }
        print("TAP_WITHDRAWN_BY_SYSTEM \(id)"); capture("withdrawn-tap-" + id)
        button(id).coordinate(withNormalizedOffset: middle).tap()
        return answered()
    }
    /// A drag across the map, made once more only when the touch log proves the simulator kept the first
    /// from the map. A drag the map was told of is never repeated, whatever came of it.
    func dragMap(from start: CGVector, to end: CGVector) {
        func drag() {
            app.coordinate(withNormalizedOffset: start).press(forDuration: 0.2,
                thenDragTo: app.coordinate(withNormalizedOffset: end))
            RunLoop.current.run(until: Date().addingTimeInterval(1.5)) // The log is published 0.9 s after the touch.
            print("DRAG_LOG \(app.staticTexts["touch-log"].label.suffix(900))")
        }
        drag()
        guard dragKeptFromTheMap() else { return }
        print("DRAG_KEPT_BY_SYSTEM"); capture("drag-kept-by-system")
        drag()
    }
    /// Every touch first waits for the system to say it is not one of its own gestures. In a simulator just
    /// started that answer can come after the finger has left: the gate is still undecided (0) as the touch
    /// ends, the map's recognizers never report, and no code of the app has run.
    private func dragKeptFromTheMap() -> Bool {
        guard let data = app.staticTexts["touch-log"].label.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = value["entries"] as? [String],
              let start = entries.lastIndex(where: { $0.contains(" touch") }) else { return false }
        let touch = entries[start...]
        guard !touch.contains(where: { $0.contains(" map told") || $0.contains(" action:") }),
              let end = touch.first(where: { $0.contains(" phase3 ") || $0.contains(" phase4 ") }) else { return false }
        return end.contains("_UISystemGestureGateGestureRecogni=0")
    }
    private func touchWithdrawnBeforeArrival() -> Bool {
        guard let data = app.staticTexts["touch-log"].label.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = value["entries"] as? [String],
              let start = entries.lastIndex(where: { $0.contains(" touch") }) else { return false }
        let touch = entries[start...]
        guard !touch.contains(where: { $0.contains(" phase3 ") || $0.contains(" action:") }),
              let cancelled = touch.first(where: { $0.contains(" phase4 ") }) else { return false }
        if value["touches"] as? Int == 1 { return true }
        // "+82 phase4 lag208ms …": 82 ms after the app received the touch, stamped 208 ms earlier.
        let words = cancelled.split(separator: " ")
        guard words.count >= 3, let received = Double(words[0].dropFirst()),
              let lag = Double(words[2].dropFirst(3).dropLast(2)) else { return false }
        return lag > received
    }
    func chooseNeihu() {
        let field = app.textFields["journey-search-field"]
        if !field.waitForExistence(timeout: 10), button("搜尋目的地").isHittable {
            capture("destination-entry-before-retry")
            button("搜尋目的地").tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 10)); field.tap(); field.typeText("內湖站")
        let place = app.staticTexts["內湖站"].firstMatch
        XCTAssertTrue(place.waitForExistence(timeout: 20)); capture("search-neihu-with-keyboard"); place.tap()
    }
    /// What sets a trip out from its steps: 「出發」, or for the taxi that leads at night, 「已上車」.
    var startFromSteps: XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier IN %@", ["journey-start-navigation", "journey-aboard"])).firstMatch
    }
    func selectOptionAndStart(_ option: XCUIElement) {
        let id = String(option.identifier.dropFirst("journey-option-".count))
        option.tap()
        let steps = button("journey-steps-" + id)
        XCTAssertTrue(steps.waitForExistence(timeout:15)); steps.tap()
        let start = startFromSteps
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        start.tap()
    }
    var firstOption: XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND enabled == true", "journey-option-")).firstMatch
    }
    func waitForConfirmedChoices() {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let stateLabel = self.app.staticTexts["journey-timing-state"]
            guard stateLabel.exists, let bytes = stateLabel.label.data(using: .utf8),
                  let state = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return false }
            return state["checking"] as? Bool == false && self.firstOption.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 160), .completed)
    }
}

final class MapAndSearchUsabilityTests: JourneyUsabilityTestBase {
    func testInstalledAppIconOnTheHomeScreen() {
        launch()
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let icon = springboard.icons.matching(NSPredicate(format: "label IN %@", ["一路", "OneRoad", "台北公車", "臺北公車", "TaipeiBus"])).firstMatch
        for _ in 0..<3 {
            if icon.exists && icon.isHittable { break }
            springboard.swipeLeft()
        }
        XCTAssertTrue(icon.isHittable)
        capture("app-icon-on-home-screen")
        icon.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    }
    var nativeMap: XCUIElement { app.descendants(matching: .any).matching(identifier: "native-map").firstMatch }
    func camera() -> [String: Any] {
        let probe = app.staticTexts["map-camera-state"]
        let text = probe.exists ? probe.label : nativeMap.value as? String ?? ""
        guard let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return value
    }
    func waitCamera(_ description: String, _ condition: @escaping ([String: Any]) -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition(self.camera()) }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 15), .completed, description + ": " + String(describing: camera()))
    }
    var nearest: XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "nearby-station-")).firstMatch
    }
    var stationResult: XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "station-result-")).firstMatch
    }
    func testNearestStopRecentersAfterZoomingAndPanning() {
        launch(["--test-map-controls"])
        XCTAssertTrue(nearest.waitForExistence(timeout: 90))
        nativeMap.pinch(withScale: 0.12, velocity: -2)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.24))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.40)))
        capture("map-before-nearest-stop")
        let id = String(nearest.identifier.dropFirst("nearby-station-".count))
        nearest.tap()
        waitCamera("Nearest station must be centered at street scale") { state in
            state["station"] as? String == id && (state["stationDistance"] as? Double ?? 999) < 8 &&
            (state["zoom"] as? Double ?? 0) > 16 && (state["zoom"] as? Double ?? 99) < 19
        }
        capture("nearest-stop-focused")
        button("關閉選取").tap(); XCTAssertTrue(nearest.waitForExistence(timeout: 5)); nearest.tap()
        waitCamera("Selecting the same station must work again") { ($0["stationDistance"] as? Double ?? 999) >= 0 && ($0["stationDistance"] as? Double ?? 999) < 8 }
    }
    func testNorthAndPhoneDirectionSwitching() {
        launch(["--test-map-controls", "--test-device-heading"])
        XCTAssertTrue(nearest.waitForExistence(timeout: 90))
        button("map-location").tap()
        waitCamera("North up") { ($0["mode"] as? String) == "north" && abs($0["heading"] as? Double ?? 99) < 1 }
        waitCamera("The device fan remains visible while the map faces north") {
            ($0["userMarkerVisible"] as? Bool) == true && ($0["userHeadingVisible"] as? Bool) == true &&
            ($0["stationSymbol"] as? Bool) == true && abs(($0["userFanAngle"] as? Double ?? 0) - .pi / 2) < 0.15
        }
        capture("blue-location-dot-and-direction-fan")
        button("map-location").tap()
        waitCamera("Controlled phone heading is east") { ($0["mode"] as? String) == "heading" && abs(($0["heading"] as? Double ?? 0) - 90) < 2 }
        capture("phone-heading-view")
        button("map-location").tap()
        waitCamera("Return north up") { ($0["mode"] as? String) == "north" && abs($0["heading"] as? Double ?? 99) < 1 }
        capture("north-up-view")
        button("map-location").tap()
        waitCamera("Phone direction before resetting the compass") { abs(($0["heading"] as? Double ?? 0) - 90) < 2 }
        app.descendants(matching: .any).matching(identifier: "map-compass").firstMatch.tap()
        waitCamera("Compass stops heading tracking and stays north") { ($0["mode"] as? String) == "free" && abs($0["heading"] as? Double ?? 99) < 1 }
        button("map-location").tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.24))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.34)))
        XCTAssertEqual(button("map-location").value as? String, "自由瀏覽")
        button("map-location").tap()
        waitCamera("A free map first recenters north") { ($0["mode"] as? String) == "north" && abs($0["heading"] as? Double ?? 99) < 1 }
    }
    func testStationListAndMapStayTogether() {
        launch(["--test-map-controls"])
        XCTAssertTrue(nearest.waitForExistence(timeout: 90))
        button("站牌").tap()
        XCTAssertTrue(stationResult.waitForExistence(timeout: 20))
        XCTAssertTrue(button("station-results-map").isHittable)
        capture("nearby-stations-and-map")
        waitCamera("Visible rendered station marker") { ($0["markerID"] as? String) != nil }
        let marker = camera()
        nativeMap.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: marker["markerX"] as? Double ?? 0,
            dy: marker["markerY"] as? Double ?? 0)).tap()
        waitCamera("Station detail map center") { ($0["stationDistance"] as? Double ?? -1) >= 0 && ($0["stationDistance"] as? Double ?? 999) < 8 }
        button("返回搜尋").tap()
        XCTAssertTrue(stationResult.waitForExistence(timeout: 10))
        let field = app.textFields["transit-search-field"]
        field.tap(); field.typeText("內湖")
        XCTAssertTrue(stationResult.waitForExistence(timeout: 20))
        button("station-results-map").tap()
        waitCamera("Search results are on the map") { ($0["browsing"] as? Bool) == true && ($0["queryMarkers"] as? Int ?? 0) > 0 }
        capture("station-search-results-on-map")
        stationResult.tap(); button("返回搜尋").tap()
        XCTAssertEqual(app.textFields["transit-search-field"].value as? String, "內湖")
    }
    func testDedicatedRouteKeypadAndHistory() {
        launch()
        XCTAssertTrue(button("路線").waitForExistence(timeout: 15)); button("路線").tap()
        XCTAssertTrue(button("route-key-藍").waitForExistence(timeout: 90))
        button("route-key-藍").tap(); button("route-key-2").tap(); button("route-key-7").tap()
        XCTAssertEqual(button("route-query").label, "藍27")
        let route = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "route-result-", "藍27")).firstMatch
        XCTAssertTrue(route.waitForExistence(timeout: 10)); capture("route-keypad-blue-27")
        route.tap(); button("返回搜尋").tap()
        XCTAssertEqual(button("route-query").label, "藍27")
        button("清除搜尋").tap(); capture("route-search-history")
        XCTAssertTrue(app.staticTexts["最近查看"].exists)
        button("內科").tap(); button("route-key-2").tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "route-result-", "內科通勤專車2")).firstMatch.waitForExistence(timeout: 5))
        capture("route-keypad-commuter")
        button("route-key-幹線").tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "route-result-", "幹線")).firstMatch.waitForExistence(timeout: 5))
        button("route-key-⌫").tap(); XCTAssertEqual(button("route-query").label, "幹")
        button("清除搜尋").tap(); button("route-text-keyboard").tap()
        let field = app.textFields["transit-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5)); field.tap(); field.typeText("南京")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "route-result-", "南京")).firstMatch.waitForExistence(timeout: 10))
        capture("route-text-search")
        button("路線專用鍵盤").tap()
        // The system keyboard slides away before the route keypad settles in its place.
        let key = button("route-key-3")
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: key)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed)
    }
}

final class JourneyUsabilityTests: JourneyUsabilityTestBase {
    func testWaitingTrackingAndCompleteTrip() throws {
        launch(["--preview-boarding-fixture", "--usability-fixture"])
        let second = button("boarding-vehicle-TEST-02")
        XCTAssertTrue(second.waitForExistence(timeout: 90))
        XCTAssertTrue(button("boarding-vehicle-TEST-01").isHittable)
        XCTAssertTrue(button("boarding-vehicle-TEST-03").isHittable)
        XCTAssertTrue(button("journey-board").isHittable)
        capture("waiting-clean")
        let tracked = app.buttons.matching(NSPredicate(format: "identifier == %@ AND value == %@", "boarding-vehicle-TEST-02", "追蹤中")).firstMatch
        XCTAssertTrue(tapMiddle("boarding-vehicle-TEST-02", shows: tracked)); capture("track-second")
        second.tap(); XCTAssertEqual(second.value as? String, "已選擇")
        second.tap(); XCTAssertEqual(second.value as? String, "追蹤中")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.26))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.31)))
        XCTAssertEqual(second.value as? String, "已選擇"); capture("pan-without-losing-the-bus")
        second.tap(); XCTAssertEqual(second.value as? String, "追蹤中")
        button("journey-options").tap(); button("返回地圖").tap()
        XCTAssertEqual(second.value as? String, "追蹤中"); capture("tracking-after-options-return")
        button("journey-board").tap()
        XCTAssertTrue(button("journey-alight").waitForExistence(timeout: 5)); capture("on-board")
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("TEST-02"))
        // Each is its own target: the line, the plate under it and the buttons below never share a point.
        let line = button("journey-ride-stops").frame, plate = button("journey-onboard-vehicle").frame
        XCTAssertGreaterThanOrEqual(plate.minY - line.maxY, -0.5, "The plate covers the line above it")
        XCTAssertGreaterThanOrEqual(button("journey-alight").frame.minY - plate.maxY, -0.5, "The plate covers the buttons below it")
        chooseInTripMenu("返回等車")
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 5))
        button("journey-board").tap(); button("journey-alight").tap()
        XCTAssertTrue(button("journey-arrive").waitForExistence(timeout: 5)); capture("walk-last-leg")
        button("journey-arrive").tap(); capture("arrived")
        button("完成").tap()
        XCTAssertTrue(button("搜尋目的地").waitForExistence(timeout: 5))
    }
    func testAllArrivingVehiclesAndOnboardStopsKeepTheConfirmedPlate() throws {
        launch(["--preview-boarding-fixture", "--usability-fixture"])
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 90))
        // A started trip shows what remains (summaryLabel(remaining:), since 1.8.11), not the whole trip.
        let total = app.staticTexts["journey-total-duration"].label
        XCTAssertTrue(total.contains("剩餘約") || total.contains("剩餘行程約"), total)
        // The card can still be settling into the dock when it first becomes accessible; a tap it
        // misses must be answered by the next one rather than leaving the list unreachable.
        let done = button("journey-vehicles-done")
        button("journey-all-vehicles").tap()
        if !done.waitForExistence(timeout: 5) { capture("arriving-vehicles-first-tap-missed"); button("journey-all-vehicles").tap() }
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        capture("all-departed-before-scroll")
        if !button("boarding-vehicle-TEST-04").exists { app.swipeUp() }
        XCTAssertTrue(button("boarding-vehicle-TEST-04").waitForExistence(timeout: 10))
        if !button("boarding-vehicle-TEST-04").isHittable { app.swipeUp() }
        XCTAssertTrue(button("boarding-vehicle-TEST-04").isHittable)
        capture("all-departed-arriving-vehicles")
        button("journey-vehicles-done").tap()
        button("journey-board").tap()
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("選擇搭乘車牌"))
        button("journey-onboard-vehicle").tap()
        let pick = button("onboard-choose-TEST-03")
        XCTAssertTrue(pick.waitForExistence(timeout: 5)); pick.tap()
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("TEST-03"))
        XCTAssertTrue(app.staticTexts["journey-next-stop"].label.contains("下一站"))
        let alighting = app.staticTexts["journey-alighting-time"].label
        XCTAssertTrue(alighting.contains("還有") || alighting.contains("位置更新中"),
            "A single GPS fix must show stop progress or a delayed-position status instead of a fabricated time")
        capture("onboard-next-stop-and-alighting-time")
        button("journey-ride-stops").tap()
        XCTAssertTrue(app.staticTexts["onboard-confirmed-plate"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["onboard-confirmed-plate"].label, "TEST-03")
        XCTAssertGreaterThan(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "onboard-stop-")).count, 1)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "暫時裁撤")).firstMatch.exists)
        capture("confirmed-bus-times-at-upcoming-stops")
        button("journey-stops-done").tap()
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("TEST-03"))
        button("journey-options").tap(); button("返回地圖").tap()
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("TEST-03"))
        XCTAssertTrue(button("journey-alight").isHittable)
    }
    func testTransferShowsTheNextBus() throws {
        launch(["--preview-boarding-fixture", "--preview-transfer-fixture", "--usability-fixture", "--test-map-controls"])
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 90))
        let firstRoute = app.staticTexts["boarding-route"].label
        capture("transfer-first-bus")
        XCTAssertTrue(button("journey-board").isEnabled)
        XCTAssertTrue(button("journey-board").isHittable)
        // Wait for the initial bottom-dock insertion to finish before touching it.
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(tapMiddle("journey-board", leadsTo: "journey-alight"))
        button("journey-alight").tap()
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 5))
        let secondRoute = app.staticTexts["boarding-route"].label
        XCTAssertNotEqual(firstRoute, secondRoute)
        capture("transfer-second-bus")
        XCTAssertTrue(tapMiddle("journey-board", leadsTo: "journey-alight"))
        button("journey-alight").tap()
        XCTAssertTrue(button("journey-arrive").waitForExistence(timeout: 5))
        button("journey-arrive").tap(); button("完成").tap()
        XCTAssertTrue(button("搜尋目的地").waitForExistence(timeout: 5))
    }
    func testSearchCompareCancelAndReturnFromWalkingMap() throws {
        launch(["--test-journey-selection"])
        XCTAssertTrue(button("搜尋目的地").waitForExistence(timeout: 10)); button("搜尋目的地").tap()
        chooseNeihu()
        XCTAssertTrue(firstOption.waitForExistence(timeout: 60))
        waitForConfirmedChoices()
        if button("journey-all-options").exists { button("journey-all-options").tap() }
        XCTAssertTrue(app.navigationBars["路線"].exists)
        let options = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-option-"))
        // The full list keeps every reasonable verified trade-off (#42), so live data can offer
        // more than three; the leading recommendations must still be visible at once.
        XCTAssertGreaterThanOrEqual(options.count, 1)
        capture("choose-a-route-before-fit-check")
        // Live data can swap a row in this very second, and a row on its way in cannot be touched yet. One that
        // needs scrolling stays out of reach however long this waits.
        for index in 0..<min(3, options.count) {
            let reachable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in options.count <= index || options.element(boundBy: index).isHittable }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [reachable], timeout: 15), .completed, "The leading options must fit without scrolling")
        }
        // Asked in one query: live data can drop a row while they are being read one by one.
        XCTAssertEqual(options.matching(NSPredicate(format: "label CONTAINS %@", "今日未營運")).count, 0)
        capture("choose-a-route")
        let selectedID = String(firstOption.identifier.dropFirst("journey-option-".count))
        // Walking verification may reorder recommendations before confirmation.
        // Select the captured itinerary, rather than whatever later occupies its old row.
        selectOptionAndStart(button("journey-option-" + selectedID))
        XCTAssertTrue(button("journey-walk-to-stop").waitForExistence(timeout: 10))
        XCTAssertTrue(button("journey-options").waitForExistence(timeout: 5))
        capture("selected-neihu-route")
        XCTAssertEqual(app.staticTexts["journey-selected-state"].label, selectedID)
        button("journey-walk-to-stop").tap()
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(button("journey-board").isHittable); capture("walking-on-the-same-map")
        // Once navigation has started, the trip button opens the itinerary directly.
        button("journey-options").tap()
        capture("full-itinerary")
        XCTAssertTrue(app.navigationBars["行程"].waitForExistence(timeout: 10))
        // Live recommendations may open with a YouBike leg; its in-app guidance is the bike button.
        let walk = button("journey-in-app-walk-0"), bike = button("journey-in-app-bike-0")
        let firstLeg = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in walk.exists || bike.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [firstLeg], timeout: 10), .completed)
        (walk.exists ? walk : bike).tap()
        let maps = XCUIApplication(bundleIdentifier: "com.apple.Maps")
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertNotEqual(maps.state, .runningForeground)
        capture("walking-in-the-app")
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["journey-selected-state"].label, selectedID)
        button("journey-options").tap(); button("更改").tap()
        XCTAssertTrue(app.textFields["journey-search-field"].waitForExistence(timeout: 5))
        app.textFields["journey-search-field"].tap(); app.textFields["journey-search-field"].typeText("xyzqzz")
        capture("edit-destination")
        button("取消").tap()
        // Cancelling an edit during a started trip returns to the same itinerary.
        XCTAssertTrue(app.navigationBars["行程"].waitForExistence(timeout: 5))
        button("更改").tap()
        let field = app.textFields["journey-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5)); field.tap(); field.typeText("西門町")
        let west = app.staticTexts["西門町"].firstMatch
        XCTAssertTrue(west.waitForExistence(timeout: 20)); west.tap()
        XCTAssertTrue(firstOption.waitForExistence(timeout: 60))
        XCTAssertTrue(app.navigationBars["路線"].exists); capture("changed-destination")
    }
    func testLargerTextKeepsTheMainActionsVisible() throws {
        launch(["--preview-boarding-fixture", "--usability-fixture",
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"])
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 90))
        XCTAssertTrue(button("journey-board").isHittable)
        XCTAssertTrue(button("journey-walk-to-stop").isHittable)
        XCTAssertTrue(button("boarding-vehicle-TEST-03").isHittable)
        capture("waiting-larger-text")
        button("boarding-vehicle-TEST-01").tap(); button("journey-board").tap()
        XCTAssertTrue(button("journey-alight").waitForExistence(timeout: 5))
        XCTAssertTrue(button("journey-alight").isHittable)
        XCTAssertTrue(button("journey-ride-stops").isHittable)
        capture("onboard-larger-text")
    }
}

// Marketing images use the actual interface and official live data. No vehicle,
// ETA or journey fixtures are permitted in this class.
final class AppStoreScreenshotTests: JourneyUsabilityTestBase {
    func waitRenderedMap(_ condition: @escaping ([String: Any]) -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let probe = self.app.staticTexts["map-camera-state"]
            guard probe.exists else { return false }
            let text = probe.label
            guard let data = text.data(using: .utf8),
                  let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return condition(state)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 60), .completed)
    }
    func testStoreLiveBusIn3D() {
        let route = ProcessInfo.processInfo.environment["BUS_STORE_VEHICLE_ROUTE"] ?? "307"
        launch(["--preview-vehicle-route", route, "--test-map-controls"])
        XCTAssertTrue(button("停止跟車").waitForExistence(timeout: 90))
        // Freeze the camera, while live bus positions continue updating, before framing
        // a store image. A continuously following camera never has a settled frame.
        button("停止跟車").tap()
        waitRenderedMap { ($0["pitch"] as? Double ?? 0) >= 25 && ($0["zoom"] as? Double ?? 0) >= 17 && ($0["cameraMoving"] as? Bool) == false && ($0["fleetVisible"] as? Int ?? 0) > 0 }
        let map = app.descendants(matching: .any).matching(identifier: "native-map").firstMatch
        map.rotate(.pi / 4, withVelocity: 1)
        map.pinch(withScale: 1.45, velocity: 1)
        waitRenderedMap { ($0["zoom"] as? Double ?? 0) >= 17 && ($0["cameraMoving"] as? Bool) == false && ($0["fleetVisible"] as? Int ?? 0) > 0 }
        capture("store-07-live-bus-in-3d")
        // Opening vehicle details changes the map inset; 3D framing must remain.
        button("車輛資訊").tap()
        XCTAssertTrue(button("跟隨公車").waitForExistence(timeout: 10))
        waitRenderedMap { ($0["pitch"] as? Double ?? 0) >= 25 && ($0["zoom"] as? Double ?? 0) >= 17 && ($0["cameraMoving"] as? Bool) == false }
        capture("store-07-live-bus-with-details")
    }
    var nearest: XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "nearby-station-")).firstMatch
    }
    func testStoreHomeAndRouteSearch() {
        launch()
        XCTAssertTrue(nearest.waitForExistence(timeout: 90))
        capture("store-01-nearby-map")
        button("point.topleft.down.to.point.bottomright.curvepath").press(forDuration: 0.15)
        XCTAssertTrue(button("route-key-藍").waitForExistence(timeout: 15))
        button("route-key-藍").tap(); button("route-key-2").tap(); button("route-key-7").tap()
        let route = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "route-result-", "藍27")).firstMatch
        XCTAssertTrue(route.waitForExistence(timeout: 10))
        capture("store-03-route-keypad")
        route.tap()
        XCTAssertTrue(button("返回搜尋").waitForExistence(timeout: 10))
        capture("store-04-route-map")
    }
    func testStoreStationAndInAppWalking() {
        launch(["--test-map-controls", "--preview-station-walk-fixture"])
        XCTAssertTrue(button("map-station-expand").waitForExistence(timeout: 90))
        waitRenderedMap { ($0["cameraMoving"] as? Bool) == false }
        capture("store-11-live-station-tag")
        button("map-station-expand").press(forDuration: 0.15)
        XCTAssertTrue(button("map-station-walk").waitForExistence(timeout: 10))
        button("map-station-walk").press(forDuration: 0.15)
        waitRenderedMap { ($0["stationWalkPoints"] as? Int ?? 0) >= 2 && ($0["pitch"] as? Double ?? 90) < 1 && ($0["cameraMoving"] as? Bool) == false }
        XCTAssertEqual(app.state, .runningForeground)
        capture("store-12-in-app-walking")
    }
    func testStoreRealDestinationAndItinerary() {
        launch(["--test-map-controls", "--test-journey-selection"])
        XCTAssertTrue(button("home-destination-search").waitForExistence(timeout: 90))
        button("home-destination-search").tap(); chooseNeihu()
        let choices = app.buttons.matching(NSPredicate(format:"identifier == %@ OR identifier == %@","journey-all-options","journey-options")).firstMatch
        if !choices.waitForExistence(timeout:90) {
            XCTAssertTrue(button("journey-retry-search").waitForExistence(timeout: 15))
            XCTAssertTrue(button("journey-empty-other-transport").exists)
            capture("store-real-search-closed-service-next-steps")
            return
        }
        choices.tap()
        XCTAssertTrue(firstOption.waitForExistence(timeout: 60))
        waitForConfirmedChoices()
        capture("store-02-trip-choices")
        let selectedID = String(firstOption.identifier.dropFirst("journey-option-".count))
        button("journey-option-" + selectedID).tap()
        let steps=button("journey-steps-"+selectedID)
        XCTAssertTrue(steps.waitForExistence(timeout:15)); steps.tap()
        XCTAssertTrue(app.navigationBars["行程"].waitForExistence(timeout: 10))
        XCTAssertTrue(button("journey-start-navigation").exists)
        XCTAssertFalse(button("journey-board").exists,"A real route preview must not start navigation")
        capture("store-06-full-itinerary")
        button("journey-back").tap()
        XCTAssertTrue(button("journey-all-options").waitForExistence(timeout:15))
        capture("store-05-boarding-map")
    }
    func testStoreRealYouBikeConnection() {
        // Real station availability and production routing, with no mock fleet or
        // synthetic dock counts. This capture must never use --usability-fixture.
        launch(["--test-map-controls", "--test-journey-selection"])
        XCTAssertTrue(button("home-destination-search").waitForExistence(timeout: 90))
        // Use an actual rendered station pin and its fresh operator report. This
        // remains usable outside metro operating hours and never invents counts.
        waitRenderedMap { state in
            state["cameraMoving"] as? Bool == false && !(state["visibleBikePins"] as? [[String: Any]] ?? []).isEmpty
        }
        let probe = app.staticTexts["map-camera-state"]
        let camera = try! JSONSerialization.jsonObject(with: probe.label.data(using: .utf8)!) as! [String: Any]
        let pins = camera["visibleBikePins"] as? [[String: Any]] ?? []
        let map = app.descendants(matching: .any).matching(identifier: "native-map").firstMatch
        let card = app.descendants(matching: .any).matching(identifier: "bike-station-card").firstMatch
        for pin in pins {
            guard let x = pin["x"] as? Double, let y = pin["y"] as? Double,
                  x > 25, x < map.frame.width - 80, y > 110, y < map.frame.height - 210 else { continue }
            map.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).tap()
            if card.waitForExistence(timeout: 4) { break }
        }
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        let report = app.staticTexts["bike-station-report"]
        XCTAssertTrue(report.exists)
        XCTAssertFalse(report.label.contains("資料延遲") || report.label.contains("資料更新中"))
        capture("store-24-live-youbike-station")
        button("bike-station-close").tap()
        button("home-destination-search").tap()
        chooseNeihu()
        if !button("journey-all-options").waitForExistence(timeout: 100) {
            XCTAssertTrue(button("journey-retry-search").waitForExistence(timeout: 15))
            XCTAssertTrue(button("journey-empty-other-transport").exists)
            capture("store-real-youbike-search-next-steps")
            return
        }
        button("journey-all-options").tap()
        XCTAssertTrue(firstOption.waitForExistence(timeout: 100)); waitForConfirmedChoices()
        capture("store-20-mixed-transit-choices")
        let bicycle = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND (label CONTAINS %@ OR label CONTAINS %@)", "journey-option-", "YouBike", "騎車")).firstMatch
        for _ in 0..<4 {
            if bicycle.exists { break }
            app.swipeUp()
        }
        // Availability and the current departure window can legitimately make a
        // bike connection noncompetitive; the station capture is still genuine.
        guard bicycle.waitForExistence(timeout: 10) else { return }
        let id = String(bicycle.identifier.dropFirst("journey-option-".count))
        bicycle.tap()
        XCTAssertTrue(button("journey-steps-" + id).waitForExistence(timeout: 15))
        capture("store-21-youbike-transit-map")
        button("journey-steps-" + id).tap()
        let pickup = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-bike-pickup-")).firstMatch
        for _ in 0..<3 { if pickup.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(pickup.isHittable)
        capture("store-22-youbike-transit-steps")
        pickup.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "bike-station-card").firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["bike-station-report"].exists)
        capture("store-23-live-youbike-availability")
    }
    // Footage for the store's app preview: the same real screens as the screenshots, at a
    // viewer's pace. Each step leaves its time and tap point in the log, for the edit.
    var previewMarks: [String] = []
    func mark(_ name: String, _ element: XCUIElement? = nil) {
        var line = "PREVIEW_MARK \(name) \(String(format: "%.2f", Date().timeIntervalSince1970))"
        if let frame = element?.frame { line += " \(Int(frame.midX)) \(Int(frame.midY))" }
        print(line); previewMarks.append(line)
    }
    func hold(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }
    func leaveMarks() {
        let marks = XCTAttachment(string: previewMarks.joined(separator: "\n"))
        marks.name = "preview-marks"; marks.lifetime = .keepAlways; add(marks)
    }
    // A hosted simulator draws in bursts with gaps of a tenth of a second and more, so anything meant
    // to look smooth is done at a quarter of its speed here and played four times faster in the edit.
    func slowDrag(fromY: CGFloat, toY: CGFloat, pointsPerSecond: CGFloat) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: fromY))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: toY))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: XCUIGestureVelocity(pointsPerSecond), thenHoldForDuration: 0.4)
    }
    func testPreviewReel1LiveBus() {
        let route = ProcessInfo.processInfo.environment["BUS_STORE_VEHICLE_ROUTE"] ?? "307"
        launch(["--preview-vehicle-route", route, "--test-map-controls"])
        XCTAssertTrue(button("停止跟車").waitForExistence(timeout: 90))
        waitRenderedMap { ($0["fleetVisible"] as? Int ?? 0) > 0 }
        // The camera keeps the bus while the map turns and closes in around it.
        let map = app.descendants(matching: .any).matching(identifier: "native-map").firstMatch
        mark("bus-following"); hold(5)
        mark("bus-rotate"); map.rotate(.pi / 2.2, withVelocity: 0.05); mark("bus-rotated"); hold(3)
        mark("bus-zoom"); map.pinch(withScale: 1.6, velocity: 0.03); mark("bus-zoomed"); hold(4)
        let details = button("車輛資訊")
        if details.waitForExistence(timeout: 5) {
            mark("bus-details", details); details.tap(); hold(14)
        }
        mark("bus-end"); leaveMarks()
    }
    func testPreviewReel2PlanTrip() {
        launch(["--test-map-controls", "--test-journey-selection"])
        let search = button("home-destination-search")
        XCTAssertTrue(search.waitForExistence(timeout: 90)); hold(2)
        mark("plan-search", search); search.tap()
        // Typed here rather than through chooseNeihu: its screenshots would freeze the picture mid-search.
        let field = app.textFields["journey-search-field"]
        if !field.waitForExistence(timeout: 10), button("搜尋目的地").isHittable { button("搜尋目的地").tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10)); hold(0.8)
        mark("plan-field", field); field.tap(); hold(0.8)
        mark("plan-type"); field.typeText("內湖站")
        let place = app.staticTexts["內湖站"].firstMatch
        XCTAssertTrue(place.waitForExistence(timeout: 20)); hold(1.2)
        mark("plan-place", place); place.tap(); mark("plan-chosen")
        let choices = app.buttons.matching(NSPredicate(format:"identifier == %@ OR identifier == %@","journey-all-options","journey-options")).firstMatch
        guard choices.waitForExistence(timeout: 90) else { mark("plan-closed"); leaveMarks(); return }
        hold(2.5); mark("plan-all", choices); choices.tap()
        XCTAssertTrue(firstOption.waitForExistence(timeout: 60)); waitForConfirmedChoices()
        mark("plan-choices"); hold(5)
        let id = String(firstOption.identifier.dropFirst("journey-option-".count))
        mark("plan-option", firstOption); button("journey-option-" + id).tap()
        let steps = button("journey-steps-" + id)
        XCTAssertTrue(steps.waitForExistence(timeout: 15)); hold(5)
        mark("plan-steps", steps); steps.tap()
        XCTAssertTrue(app.navigationBars["行程"].waitForExistence(timeout: 10))
        mark("plan-itinerary"); hold(4)
        mark("plan-scroll"); slowDrag(fromY: 0.8, toY: 0.24, pointsPerSecond: 45); mark("plan-scrolled"); hold(4)
        mark("plan-end"); leaveMarks()
    }
    func testPreviewReel3StationWalk() {
        launch(["--test-map-controls", "--preview-station-walk-fixture"])
        let expand = button("map-station-expand")
        XCTAssertTrue(expand.waitForExistence(timeout: 90))
        waitRenderedMap { ($0["cameraMoving"] as? Bool) == false }
        mark("station-tag"); hold(4)
        mark("station-expand", expand); expand.press(forDuration: 0.15)
        let walk = button("map-station-walk")
        XCTAssertTrue(walk.waitForExistence(timeout: 10)); hold(5)
        mark("station-walk", walk); walk.press(forDuration: 0.15)
        waitRenderedMap { ($0["stationWalkPoints"] as? Int ?? 0) >= 2 && ($0["cameraMoving"] as? Bool) == false }
        mark("station-walking"); hold(4)
        let map = app.descendants(matching: .any).matching(identifier: "native-map").firstMatch
        mark("station-turn"); map.rotate(.pi / 3, withVelocity: 0.05); mark("station-turned"); hold(3)
        mark("station-zoom"); map.pinch(withScale: 1.4, velocity: 0.03); mark("station-zoomed"); hold(4)
        mark("station-end"); leaveMarks()
    }
    func testPreviewReel4RouteSearch() {
        launch(["--test-map-controls"])
        XCTAssertTrue(nearest.waitForExistence(timeout: 90)); hold(3)
        let routes = button("point.topleft.down.to.point.bottomright.curvepath")
        mark("routes-open", routes); routes.press(forDuration: 0.15)
        XCTAssertTrue(button("route-key-藍").waitForExistence(timeout: 15)); hold(1.2)
        for key in ["藍", "2", "7"] {
            let pad = button("route-key-" + key)
            mark("routes-key-" + key, pad); pad.tap(); hold(0.35)
        }
        let route = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "route-result-", "藍27")).firstMatch
        XCTAssertTrue(route.waitForExistence(timeout: 10)); hold(1.5)
        mark("routes-result", route); route.tap()
        XCTAssertTrue(button("返回搜尋").waitForExistence(timeout: 10))
        mark("routes-map"); hold(6)
        let map = app.descendants(matching: .any).matching(identifier: "native-map").firstMatch
        mark("routes-zoom"); map.pinch(withScale: 1.6, velocity: 0.03); mark("routes-zoomed"); hold(3)
        mark("routes-turn"); map.rotate(.pi / 3, withVelocity: 0.05); mark("routes-turned"); hold(4)
        mark("routes-end"); leaveMarks()
    }
    func testPrivacyAndSupportAreAccessible() {
        launch()
        XCTAssertTrue(button("資料來源與地圖設定").waitForExistence(timeout: 20))
        button("資料來源與地圖設定").tap()
        XCTAssertTrue(app.navigationBars["資訊與設定"].waitForExistence(timeout: 10))
        for _ in 0..<4 {
            if button("app-privacy-policy").isHittable && button("app-support").isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(button("app-privacy-policy").isHittable)
        XCTAssertTrue(button("app-support").isHittable)
        capture("store-private-links-verification")
    }
}

final class AnimationUsabilityTests: JourneyUsabilityTestBase {
    var map: XCUIElement { app.descendants(matching: .any).matching(identifier: "native-map").firstMatch }
    func camera() -> [String: Any] {
        let value = app.staticTexts["map-camera-state"].label
        guard let data = value.data(using: .utf8), let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return state
    }
    func wait(_ description: String, _ condition: @escaping ([String: Any]) -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition(self.camera()) }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 90), .completed, description + String(describing: camera()))
    }
    func assertContinuousCamera(_ state: [String: Any]) {
        let traces = state["transitions"] as? [[String: Any]] ?? []
        let moving = traces.filter { trace in
            let samples = trace["samples"] as? [[String: Double]] ?? []
            let target = trace["targetZoom"] as? Double ?? 0
            return (trace["duration"] as? Double ?? 0) > 0 && abs((samples.first?["zoom"] ?? 0) - target) > 1 &&
                abs((samples.last?["zoom"] ?? 99) - target) < 0.03
        }
        XCTAssertFalse(moving.isEmpty, "A zoom-changing camera transition must be measured.")
        for trace in moving {
            let samples = trace["samples"] as? [[String: Double]] ?? []
            let start = samples.first?["zoom"] ?? 0, target = trace["targetZoom"] as? Double ?? 0
            let span = target - start
            let intermediate = samples.filter { sample in
                let progress = ((sample["zoom"] ?? start) - start) / span
                return progress > 0.05 && progress < 0.95
            }
            XCTAssertGreaterThanOrEqual(intermediate.count, 3, "The map must render intermediate viewpoints, not jump straight to the end.")
        }
        let attachment = XCTAttachment(string: String(describing: traces))
        attachment.name = "measured-camera-transition-frames"; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testCityCameraMovesContinuouslyAndReturnsToTheSameView() {
        launch(["--test-map-controls", "--test-transitions", "--city-fleet-fixture", "--usability-fixture"])
        wait("Controlled fleet and initial street camera are ready") { ($0["fleetInput"] as? Int) == 2500 && ($0["zoom"] as? Double ?? 0) > 16 && ($0["pitch"] as? Double ?? 90) < 1 && ($0["cameraMoving"] as? Bool) == false }
        let local = camera()
        button("city-fleet-toggle").press(forDuration: 0.15)
        Thread.sleep(forTimeInterval: 1)
        if camera()["cityMode"] as? Bool != true {
            button("city-fleet-toggle").tap()
        }
        wait("City framing settles") { state in
            let trace = (state["transitions"] as? [[String: Any]])?.last
            let samples = trace?["samples"] as? [[String: Double]] ?? []
            return state["cityMode"] as? Bool == true && state["cameraMoving"] as? Bool == false && abs((state["zoom"] as? Double ?? 99) - (trace?["targetZoom"] as? Double ?? 0)) < 0.03 &&
                samples.count >= 3 && (samples.last?["t"] ?? 0) >= (trace?["duration"] as? Double ?? 99)
        }
        let overview = camera(); assertContinuousCamera(overview); capture("continuous-city-camera-and-subtle-controls")
        let hit = camera()
        XCTAssertNotNil(hit["busHitID"])
        map.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: hit["busHitX"] as? Double ?? -10,
            dy: hit["busHitY"] as? Double ?? -10)).tap()
        wait("The selected bus remains centered") { ($0["zoom"] as? Double ?? 0) > 16 && !($0["selectedVehicle"] as? String ?? "").isEmpty && ($0["cameraMoving"] as? Bool) == false }
        XCTAssertLessThan(camera()["fleetSampled"] as? Int ?? 2500, 500, "Street-scale tracking must avoid evaluating most off-screen vehicles.")
        capture("focused-bus-with-offscreen-motion-culled")
        button("關閉選取").tap()
        wait("Returning restores the city overview") {
            ($0["selectedVehicle"] as? String ?? "") == "" && ($0["cameraMoving"] as? Bool) == false && abs(($0["zoom"] as? Double ?? 99) - (overview["zoom"] as? Double ?? 0)) < 0.03
        }
        assertContinuousCamera(camera())
        button("city-fleet-toggle").press(forDuration: 0.15)
        wait("Leaving restores the original local view") {
            ($0["cityMode"] as? Bool) == false && ($0["cameraMoving"] as? Bool) == false && abs(($0["zoom"] as? Double ?? 99) - (local["zoom"] as? Double ?? 0)) < 0.03
        }
        assertContinuousCamera(camera()); capture("local-view-restored-after-city-animation")
    }
    func testReduceMotionPreservesFramingWithoutAnimatedTravel() {
        launch(["--test-map-controls", "--test-transitions", "--test-reduce-motion", "--city-fleet-fixture", "--usability-fixture"])
        wait("Controlled fleet is ready") { ($0["fleetInput"] as? Int) == 2500 && ($0["reduceMotion"] as? Bool) == true }
        let local = camera()
        button("city-fleet-toggle").press(forDuration: 0.15)
        wait("City appears at its target without animated travel") { state in
            let trace = (state["transitions"] as? [[String: Any]])?.last
            return state["cityMode"] as? Bool == true && (trace?["duration"] as? Double) == 0 &&
                abs((state["zoom"] as? Double ?? 99) - (trace?["targetZoom"] as? Double ?? 0)) < 0.03
        }
        capture("reduce-motion-city-view")
        button("city-fleet-toggle").press(forDuration: 0.15)
        wait("Reduce Motion also restores the local view") {
            ($0["cityMode"] as? Bool) == false && abs(($0["zoom"] as? Double ?? 99) - (local["zoom"] as? Double ?? 0)) < 0.03
        }
        let traces = camera()["transitions"] as? [[String: Any]] ?? []
        XCTAssertTrue(traces.allSatisfy { ($0["duration"] as? Double) == 0 })
    }
}

final class WalkingAndReadabilityUsabilityTests: JourneyUsabilityTestBase {
    func camera() -> [String: Any] {
        guard let data = app.staticTexts["map-camera-state"].label.data(using: .utf8),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return state
    }
    func wait(_ description: String, _ condition: @escaping ([String: Any]) -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition(self.camera()) }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 90), .completed, description + String(describing: camera()))
    }
    func testRealWalkingRouteHasAccurateLocationAndVisibleOrangeOverlay() {
        launch(["--test-language", "en", "--test-map-controls", "--preview-walking-guidance", "--test-walk-at", "20"])
        wait("Verified pedestrian geometry and precise walking location are ready") {
            ($0["walkingActive"] as? Bool) == true && ($0["walkingAccuracyConfigured"] as? Bool) == true &&
            ($0["walkingPointCount"] as? Int ?? 0) > 4 && ($0["walkingAboveBuildings"] as? Bool) == true &&
            ($0["pitch"] as? Double ?? 90) < 1
        }
        XCTAssertLessThan(camera()["pitch"] as? Double ?? 90, 1)
        if ProcessInfo.processInfo.environment["BUS_TEST_DARK"] == "true" {
            XCTAssertEqual(camera()["walkingLineColor"] as? String, "#5AA2FF")
        }
        XCTAssertTrue(app.staticTexts["walking-live-status"].waitForExistence(timeout: 10))
        // The corners come from the map service's own directions for this road.
        let turn = app.staticTexts["walking-turn"]
        XCTAssertTrue(turn.waitForExistence(timeout: 60), "The next corner of a real route is named")
        print("REAL_TURN \(turn.label)")
        XCTAssertNotNil(turn.label.range(of: "^[0-9.]+ k?m · .{2,}", options: .regularExpression), turn.label)
        capture("walking-orange-casing-real-road-and-readable-controls")
    }
    func testOcclusionTurnsCameraAndWaitingActionsRemainSeparate() {
        launch(["--test-map-controls", "--test-occlusion", "--preview-boarding-fixture", "--preview-track-next", "--usability-fixture"])
        wait("An obstructed view turns to a clear side") { ($0["autoVisibilityAdjustments"] as? Int ?? 0) > 0 }
        XCTAssertTrue(camera()["following"] as? Bool == true)
        XCTAssertFalse((camera()["selectedVehicle"] as? String ?? "").isEmpty)
        let walk = button("journey-walk-to-stop"), board = button("journey-board")
        XCTAssertTrue(walk.isHittable); XCTAssertTrue(board.isHittable)
        XCTAssertGreaterThanOrEqual(board.frame.minX - walk.frame.maxX, 10)
        let arrivals = button("journey-all-vehicles"), first = button("boarding-vehicle-TEST-01")
        XCTAssertGreaterThanOrEqual(arrivals.frame.minY - first.frame.maxY, 0, "The buses on the line and the list under them are separate targets")
        capture("unobstructed-follow-with-separated-native-buttons")
        let adjustments = camera()["autoVisibilityAdjustments"] as? Int
        // Stay clear of the attribution control's expanded touch target on the
        // left, the bus label above and the location button on the right.
        dragMap(from: CGVector(dx: 0.45, dy: 0.28), to: CGVector(dx: 0.72, dy: 0.32))
        wait("Manual map movement stops automatic camera control") { ($0["following"] as? Bool) == false }
        XCTAssertEqual(camera()["autoVisibilityAdjustments"] as? Int, adjustments)
    }
}

final class StopFocusUsabilityTests: JourneyUsabilityTestBase {
    func camera() -> [String: Any] {
        guard let data = app.staticTexts["map-camera-state"].label.data(using: .utf8),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return state
    }
    func wait(_ description: String, _ condition: @escaping ([String: Any]) -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition(self.camera()) }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 90), .completed, description + String(describing: camera()))
    }
    func expandDetails() {
        let close = button("transit-details-close")
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        let origin = app.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: 200, dy: close.frame.minY - 24)).press(forDuration: 0.15,
            thenDragTo: origin.withOffset(CGVector(dx: 200, dy: 100)))
    }
    func testRouteRetainsItsStopAndShowsApproachingBusesBeforeTheRest() {
        launch(["--test-map-controls", "--preview-route-stop-fixture", "--usability-fixture"])
        XCTAssertTrue(button("map-station-expand").waitForExistence(timeout: 90))
        wait("Station camera is settled") { ($0["cameraMoving"] as? Bool) == false }
        let station = camera()["station"] as? String
        let label = app.descendants(matching: .any).matching(identifier: "map-station-inline-label").firstMatch
        XCTAssertLessThan(label.frame.height, 125)
        capture("station-name-and-arrivals-without-a-card")
        button("map-station-expand").press(forDuration: 0.15)
        if !button("map-station-details").waitForExistence(timeout: 2) {
            button("map-station-expand").tap()
        }
        XCTAssertTrue(button("map-station-details").waitForExistence(timeout: 5))
        button("map-station-details").press(forDuration: 0.15)
        expandDetails()
        let route = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "station-route-")).firstMatch
        XCTAssertTrue(route.waitForExistence(timeout: 10)); route.press(forDuration: 0.15)
        wait("Route retains the exact platform and highlights its fleet") {
            ($0["routeBoardingStation"] as? String) == station && ($0["routeFleetEmphasized"] as? Int ?? 0) >= 3
        }
        let first = button("route-approaching-TEST-01"), second = button("route-approaching-TEST-02")
        XCTAssertTrue(first.waitForExistence(timeout: 10)); XCTAssertTrue(second.exists)
        XCTAssertLessThan(first.frame.minY, second.frame.minY)
        XCTAssertFalse(button("route-approaching-TEST-05").exists, "A passed vehicle cannot be presented as an approaching bus.")
        XCTAssertTrue(button("route-other-vehicles").exists)
        capture("route-approaching-buses-with-selected-stop-and-official-time")
        first.press(forDuration: 0.15)
        wait("Tracking uses the chosen physical bus") { ($0["following"] as? Bool) == true && !($0["selectedVehicle"] as? String ?? "").isEmpty }
        XCTAssertTrue(button("返回路線").waitForExistence(timeout: 5)); button("返回路線").press(forDuration: 0.15)
        wait("Back from tracking restores the same boarding stop") { ($0["selectedVehicle"] as? String ?? "") == "" && ($0["routeBoardingStation"] as? String) == station }
        button("transit-details-close").press(forDuration: 0.15)
        wait("Route map is settled with all buses emphasized") { ($0["cameraMoving"] as? Bool) == false && ($0["routeFleetEmphasized"] as? Int ?? 0) >= 3 && ($0["fleetVisible"] as? Int ?? 0) > 0 }
        wait("The fitted route overview keeps the station label compact") { ($0["stationLabelCompact"] as? Bool) == true }
        capture("route-map-with-emphasized-physical-buses")
        button("返回站牌").press(forDuration: 0.15)
        wait("Leaving the route restores the original physical station") { ($0["station"] as? String) == station }
        capture("station-restored-after-route-and-vehicle-tracking")
    }
    func testStationWalkingStaysInTheAppAndReturnsToTheSamePlatform() {
        launch(["--test-language", "en", "--test-map-controls", "--preview-station-walk-fixture"])
        XCTAssertTrue(button("map-station-expand").waitForExistence(timeout: 90))
        wait("Station is ready") { ($0["cameraMoving"] as? Bool) == false }
        let station = camera()["station"] as? String
        button("map-station-expand").press(forDuration: 0.15)
        XCTAssertTrue(button("map-station-details").waitForExistence(timeout: 5))
        button("map-station-details").press(forDuration: 0.15); expandDetails()
        let opposite = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "station-opposite-")).firstMatch
        let walk = button("station-start-walk")
        XCTAssertTrue(opposite.exists); XCTAssertTrue(opposite.isHittable); XCTAssertTrue(walk.isHittable)
        XCTAssertGreaterThanOrEqual(opposite.frame.minX - walk.frame.maxX, 8)
        capture("separate-station-direction-and-walking-controls")
        walk.press(forDuration: 0.15)
        wait("The real pedestrian route renders inside this app") {
            ($0["stationWalkActive"] as? Bool) == true && ($0["stationWalkPoints"] as? Int ?? 0) > 4 &&
            ($0["walkingAboveBuildings"] as? Bool) == true && ($0["cameraMoving"] as? Bool) == false && ($0["pitch"] as? Double ?? 90) < 1
        }
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertNotEqual(XCUIApplication(bundleIdentifier: "com.apple.Maps").state, .runningForeground)
        // The banner names the next corner with its distance, or the way itself while there is no corner ahead.
        let corner = app.staticTexts["walking-turn"]
        if corner.exists {
            print("REAL_TURN \(corner.label)")
            XCTAssertNotNil(corner.label.range(of: "^[0-9.]+ k?m · .{2,}", options: .regularExpression), corner.label)
        } else { XCTAssertTrue(app.staticTexts["station-walk-instruction"].exists) }
        capture("in-app-pedestrian-guidance-to-a-real-stop")
        button("station-walk-close").press(forDuration: 0.15)
        wait("Closing walking restores the original platform") { ($0["stationWalkActive"] as? Bool) == false && ($0["station"] as? String) == station }
        XCTAssertTrue(button("station-start-walk").waitForExistence(timeout: 10))
        capture("same-station-after-ending-in-app-walking")
    }
}

final class CityFleetUsabilityTests: JourneyUsabilityTestBase {
    var map: XCUIElement { app.descendants(matching: .any).matching(identifier: "native-map").firstMatch }
    func camera() -> [String: Any] {
        let probe = app.staticTexts["map-camera-state"]
        let text = probe.exists ? probe.label : map.value as? String ?? ""
        guard let data = text.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return value
    }
    func wait(_ description: String, _ condition: @escaping ([String: Any]) -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition(self.camera()) }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 90), .completed, description + String(describing: camera()))
    }
    func testDenseFleetZoomTrackingAndReturn() {
        launch(["--test-map-controls", "--city-fleet-fixture", "--usability-fixture"])
        wait("Fixture was received") { ($0["fleetInput"] as? Int) == 2500 }
        let local = camera()
        button("city-fleet-toggle").tap()
        wait("All 2500 vehicles fit without the old 240-vehicle cutoff") {
            ($0["cityMode"] as? Bool) == true && ($0["fleetVisible"] as? Int) == 2500 &&
            ($0["fleetCompactModels"] as? Int) == 2500 && ($0["fleetModels"] as? Int) == 2500 &&
            ($0["fleetDetailedModels"] as? Int) == 0
        }
        capture("city-2500-gray-buses-stress")
        let firstMotion = camera()
        wait("The dense fleet continues rendering fresh GPS positions") {
            ($0["fleetDenseFrames"] as? Int ?? 0) >= 120 &&
            $0["fleetProbeID"] as? String == firstMotion["fleetProbeID"] as? String &&
            ($0["fleetProbeLongitude"] as? Double ?? 0) - (firstMotion["fleetProbeLongitude"] as? Double ?? 0) > 0.00002
        }
        capture("city-2500-gray-buses-moving")
        let profile = camera()
        XCTAssertLessThan(profile["fleetEncodeP95Ms"] as? Double ?? 1000, 25)
        let performance = XCTAttachment(string: String(describing: profile))
        performance.name = "city-2500-gray-buses-performance"; performance.lifetime = .keepAlways; add(performance)
        let overview = camera()
        XCTAssertNotNil(overview["busHitID"])
        map.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: overview["busHitX"] as? Double ?? -10,
            dy: overview["busHitY"] as? Double ?? -10)).tap()
        wait("Selecting a gray bus focuses the same 3D body while keeping the entire fleet available") {
            // The fixture's buses stand on a grid, some of them inside a building: there the camera turns or
            // flattens to keep the bus in view, a second and a half after it arrives.
            let tilted = ($0["pitch"] as? Double ?? 0) > 50, cleared = ($0["autoVisibilityAdjustments"] as? Int ?? 0) > 0
            return $0["vehicle"] as? String == overview["busHitID"] as? String && ($0["following"] as? Bool) == true &&
                ($0["zoom"] as? Double ?? 0) > 16 && (tilted || cleared) &&
                ($0["fleetModels"] as? Int ?? 0) > 0 && ($0["fleetInput"] as? Int) == 2500
        }
        capture("city-selected-3d-bus-stress")
        button("關閉選取").tap()
        wait("Return to the exact previous city view") {
            ($0["vehicle"] as? String ?? "") == "" &&
            abs(($0["zoom"] as? Double ?? 99) - (overview["zoom"] as? Double ?? 0)) < 0.1 &&
            abs(($0["latitude"] as? Double ?? 99) - (overview["latitude"] as? Double ?? 0)) < 0.0001 &&
            abs(($0["longitude"] as? Double ?? 99) - (overview["longitude"] as? Double ?? 0)) < 0.0001
        }
        capture("city-returned-to-overview-stress")
        button("city-fleet-toggle").tap()
        wait("Leaving the city restores the local viewport") {
            ($0["cityMode"] as? Bool) == false && abs(($0["zoom"] as? Double ?? 99) - (local["zoom"] as? Double ?? 0)) < 0.1
        }
    }
    func testActualOfficialFleetInTheCityView() {
        launch(["--test-map-controls"])
        wait("Actual official fleet is ready") { ($0["fleetInput"] as? Int ?? 0) > 0 }
        button("city-fleet-toggle").tap()
        wait("Actual city fleet retains gray bus bodies") {
            ($0["cityMode"] as? Bool) == true && ($0["fleetCompactModels"] as? Int ?? 0) > 0 && ($0["zoom"] as? Double ?? 99) < 15
        }
        wait("With only the search bar at the bottom, the fleet is framed in the whole map above it") {
            guard $0["cameraMoving"] as? Bool == false, let open = $0["routeViewport"] as? [String: Any] else { return false }
            return (open["y"] as? Double ?? 0) + (open["height"] as? Double ?? 0) > self.map.frame.height - 190
        }
        capture("city-official-live-fleet")
        XCTAssertFalse(app.staticTexts["2500 輛壓力測試資料"].exists)
        let details = XCTAttachment(string: String(describing: camera()))
        details.name = "city-render-counts-and-encode-cost"; details.lifetime = .keepAlways; add(details)
    }
    func testGrayBusBodiesRemainVisibleAcrossZoomAndPan() {
        launch(["--test-map-controls", "--city-fleet-fixture", "--usability-fixture"])
        wait("Dense fixture is ready") { ($0["fleetInput"] as? Int) == 2500 }
        button("city-fleet-toggle").tap()
        wait("Gray overview models are visible") { ($0["fleetCompactModels"] as? Int) == 2500 }
        let wideZoom = camera()["zoom"] as? Double ?? 0
        map.pinch(withScale: 8, velocity: 2)
        wait("Zooming keeps every visible bus a bus model") {
            ($0["zoom"] as? Double ?? 0) > wideZoom + 1.5 && ($0["fleetCompactModels"] as? Int ?? 0) > 0 &&
            ($0["fleetVisible"] as? Int ?? 0) == ($0["fleetModels"] as? Int ?? -1)
        }
        capture("city-gray-buses-mid-distance")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.3))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.4)))
        wait("Panning keeps the received fleet and visible bodies") {
            ($0["fleetInput"] as? Int) == 2500 && ($0["fleetModels"] as? Int ?? 0) > 0
        }
        capture("city-gray-buses-after-pan")
    }
}

final class NavigationOptimizationUsabilityTests: JourneyUsabilityTestBase {
    private func checkAccessAndResume(language: String) {
        launch(["--test-language",language,"--preview-boarding-fixture","--preview-access-walk","--usability-fixture","--test-journey-selection"])
        let instruction = app.staticTexts["journey-current-instruction"]
        XCTAssertTrue(instruction.waitForExistence(timeout:90))
        XCTAssertTrue(instruction.label.contains(language == "en" ? "Walk to" : "步行至"))
        XCTAssertTrue(instruction.isHittable)
        XCTAssertGreaterThanOrEqual(instruction.frame.width,110,"The station name must not collapse into a narrow column")
        XCTAssertLessThanOrEqual(instruction.frame.height,72,"The primary instruction should remain a readable two-line heading")
        XCTAssertTrue(button("journey-board").isHittable)
        XCTAssertFalse(button("journey-alight").exists)
        let before = instruction.label
        capture("continuous-\(language)-01-walk-to-boarding")
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval:3)
        app.activate()
        XCTAssertTrue(instruction.waitForExistence(timeout:10))
        XCTAssertEqual(instruction.label,before)
        XCTAssertFalse(button("journey-alight").exists,"Returning to the app cannot confirm boarding")
        capture("continuous-\(language)-02-resumed-walk")
        button("journey-board").tap()
        XCTAssertTrue(button("journey-alight").waitForExistence(timeout:10))
        capture("continuous-\(language)-03-confirmed-onboard")
        button("journey-alight").tap()
        XCTAssertTrue(button("journey-arrive").waitForExistence(timeout:10))
        capture("continuous-\(language)-04-walk-from-alighting")
    }
    func testChineseAccessAndBackgroundResumeKeepTheConfirmedStep() { checkAccessAndResume(language:"zh-Hant") }
    func testEnglishAccessAndBackgroundResumeKeepTheConfirmedStep() { checkAccessAndResume(language:"en") }
    private func timing() -> [String: Any] {
        guard let bytes = app.staticTexts["journey-timing-state"].label.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [:] }
        return value
    }
    private func waitTiming(_ condition: @escaping ([String: Any]) -> Bool) {
        let test = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.staticTexts["journey-timing-state"].exists && condition(self.timing())
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [test], timeout: 150), .completed)
    }
    func testRealNeihuOptionsHaveVerifiedWalkingSeparateWaitsAndArrivalClocks() {
        launch(["--test-journey-selection", "--test-map-controls", "--preview-neihu-planning", "--test-stand-at-origin"])
        waitTiming { ($0["checking"] as? Bool) == false && ($0["options"] as? [[String: Any]] ?? []).count > 0 }
        // Before a trip starts the route pages carry their own full-list button; the trip
        // button only appears once a route is chosen (see MixedRouteMenuUsabilityTests).
        XCTAssertTrue(button("journey-all-options").waitForExistence(timeout: 10))
        button("journey-all-options").tap()
        XCTAssertTrue(app.navigationBars["路線"].waitForExistence(timeout: 10))
        let state = timing(), records = state["options"] as? [[String: Any]] ?? []
        XCTAssertGreaterThanOrEqual(records.count, 1)
        for (index, record) in records.enumerated() {
            XCTAssertEqual(record["verified"] as? Bool, true)
            XCTAssertNotEqual(record["label"] as? String, "少轉乘", "A one-transfer option cannot claim fewer transfers than a direct bus")
            let total = record["total"] as? Double ?? -1
            let walking = record["walking"] as? Double ?? -1, waiting = record["waiting"] as? Double ?? -1, riding = record["riding"] as? Double ?? -1
            XCTAssertEqual(total, walking + waiting + riding, accuracy: 0.01)
            XCTAssertFalse((record["arrival_label"] as? String ?? "").isEmpty)
            if (record["unknown"] as? Int ?? 0) > 0 { XCTAssertEqual(record["arrival_label"] as? String, "抵達待確認") }
            let choice = button("journey-option-" + (record["id"] as? String ?? ""))
            XCTAssertTrue(choice.waitForExistence(timeout: 5))
            XCTAssertTrue(choice.isEnabled)
            if index < 3 { XCTAssertTrue(choice.isHittable, "The leading verified choices must be visible without scrolling") }
            XCTAssertTrue(choice.label.contains("候車") || choice.label.contains("步行即可"))
        }
        Thread.sleep(forTimeInterval: 17)
        XCTAssertEqual((timing()["options"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String },
                       records.compactMap { $0["id"] as? String }, "Live updates must not move or replace choices while comparing")
        capture("optimized-neihu-options-and-times")
        let report = XCTAttachment(string: String(describing: state))
        report.name = "navigation-optimized-timing-report"; report.lifetime = .keepAlways; add(report)
        if button("journey-refresh-options").exists {
            button("journey-refresh-options").tap()
            let refreshed = timing()
            XCTAssertEqual(refreshed["selected"] as? String, (refreshed["options"] as? [[String: Any]])?.first?["id"] as? String)
            XCTAssertEqual(refreshed["checking"] as? Bool, false, "Refreshing verified choices should reuse their pedestrian routes")
            capture("optimized-explicitly-refreshed-options")
        }
        let choice = firstOption
        let identity = choice.identifier
        selectOptionAndStart(choice)
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 10))
        capture("optimized-neihu-waiting-and-arrival")
        button("journey-options").tap(); button("返回地圖").tap()
        XCTAssertEqual(timing()["selected"] as? String, String(identity.dropFirst("journey-option-".count)))
    }
    func testBoardingUsesRemainingTravelAndPreservesTheConfirmedPlate() {
        launch(["--test-journey-selection", "--preview-boarding-fixture", "--preview-cooperated-fixture", "--usability-fixture"])
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 90))
        let first = timing()
        let before = (first["options"] as? [[String: Any]])?.first?["total"] as? Double ?? -1
        XCTAssertGreaterThan(before, 0)
        button("boarding-vehicle-TEST-01").tap(); button("journey-board").tap()
        XCTAssertTrue(button("journey-onboard-vehicle").waitForExistence(timeout: 10))
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("TEST-01"))
        let current = timing()
        let rideCount = (current["options"] as? [[String: Any]])?.first?["ride_stop_count"] as? Int ?? 0
        let boarding = (current["options"] as? [[String: Any]])?.first?["boarding_name"] as? String ?? ""
        XCTAssertGreaterThan(rideCount, 0)
        XCTAssertFalse(app.staticTexts["journey-next-stop"].label.contains("下一站 · " + boarding))
        XCTAssertTrue(app.staticTexts["journey-alighting-time"].label.contains("還有 \(rideCount) 站"), "A GPS fix before boarding must not add the already-boarded stop")
        let after = (current["options"] as? [[String: Any]])?.first?["total"] as? Double ?? before
        XCTAssertLessThan(after, before, "Already spent access/wait time must not remain in the destination clock")
        XCTAssertTrue(app.staticTexts["journey-total-duration"].label.contains("剩餘"))
        capture("optimized-onboard-remaining-time")
        button("journey-options").tap()
        XCTAssertTrue(app.staticTexts["journey-duration-breakdown"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["journey-duration-breakdown"].label.contains("剩餘"))
        XCTAssertTrue(app.staticTexts["journey-walk-status-0"].label.hasPrefix("已走到"))
        XCTAssertTrue(app.staticTexts["journey-ride-status-0"].label.contains("搭乘中 · TEST-01"))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "路線到站：")).firstMatch.exists)
        capture("optimized-onboard-itinerary-remaining-time")
        button("返回地圖").tap()
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("TEST-01"))
        chooseInTripMenu("返回等車")
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 10))
    }
}

final class EnglishModeUsabilityTests: JourneyUsabilityTestBase {
    private func probe(_ id: String) -> [String: Any] {
        guard let data = app.staticTexts[id].label.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return value
    }
    private func waitProbe(_ id: String, _ condition: @escaping ([String: Any]) -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.staticTexts[id].exists && condition(self.probe(id))
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 160), .completed)
    }
    func testEnglishBrowsingShowsOfficialTimesWithBilingualStops() {
        launch(["--test-language", "en", "--preview-browse-fixture", "--preview-cooperated-fixture", "--preview-details", "--usability-fixture"])
        XCTAssertTrue(app.staticTexts["browse-hero-official-arrival"].waitForExistence(timeout: 90))
        XCTAssertTrue(app.staticTexts["browse-hero-official-arrival"].isHittable, "The official time should be visible before scrolling")
        let official = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "browse-official-arrival-")).firstMatch
        XCTAssertTrue(official.waitForExistence(timeout: 90))
        for _ in 0..<3 { if official.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(official.isHittable)
        XCTAssertTrue(official.label.contains("min") || official.label == "Time unavailable")
        XCTAssertTrue(app.staticTexts["Official arrival times"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "stops left")).firstMatch.exists)
        capture("english-official-browse-and-bilingual-stops")
    }
    func testLanguageSwitchPreservesFollowingAndPersistsAfterRelaunch() {
        let flags = ["--test-map-controls", "--test-journey-selection", "--preview-boarding-fixture", "--preview-cooperated-fixture", "--usability-fixture"]
        launch(flags)
        XCTAssertTrue(button("boarding-vehicle-TEST-01").waitForExistence(timeout: 90)); button("boarding-vehicle-TEST-01").tap()
        waitProbe("map-camera-state") { ($0["following"] as? Bool) == true }
        let before = probe("map-camera-state")
        button("資料來源與地圖設定").tap()
        let toggle = app.switches["app-language-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        let nativeSwitch = toggle.descendants(matching: .switch).firstMatch
        XCTAssertTrue(nativeSwitch.waitForExistence(timeout: 5)); nativeSwitch.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        XCTAssertTrue(app.navigationBars["Information & settings"].waitForExistence(timeout: 5))
        capture("english-settings-switch")
        button("Done").tap()
        waitProbe("map-camera-state") { ($0["language"] as? String) == "en" && ($0["following"] as? Bool) == true }
        let after = probe("map-camera-state")
        XCTAssertEqual(after["selectedVehicle"] as? String, before["selectedVehicle"] as? String)
        XCTAssertEqual(after["selectedJourney"] as? String, before["selectedJourney"] as? String)
        XCTAssertEqual(after["zoom"] as? Double ?? 0, before["zoom"] as? Double ?? 0, accuracy: 0.15)
        XCTAssertTrue(button("journey-board").label.contains("on board"))
        capture("english-switch-preserves-followed-bus")
        app.terminate(); launch(flags + ["--persist-language-preference"])
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 90))
        XCTAssertTrue(button("journey-board").label.contains("on board"))
        button("Information and settings").tap()
        // The same native switch as above, once the sheet has settled: a point tap on the row while the
        // sheet was still rising could land beside the switch.
        let toggleBack = app.switches["app-language-toggle"]
        XCTAssertTrue(toggleBack.waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["Information & settings"].waitForExistence(timeout: 5))
        toggleBack.descendants(matching: .switch).firstMatch.tap()
        XCTAssertTrue(button("完成").waitForExistence(timeout: 5))
        button("完成").tap()
        XCTAssertEqual(button("journey-board").label, "已上車")
    }
    func testEnglishRouteAndStopSearch() {
        launch(["--test-language", "en", "--test-map-controls"])
        XCTAssertTrue(button("Routes").waitForExistence(timeout: 90)); button("Routes").tap()
        XCTAssertTrue(button("route-key-藍").waitForExistence(timeout: 10))
        XCTAssertEqual(button("route-key-藍").label, "Blue")
        button("route-key-藍").tap(); button("route-key-2").tap(); button("route-key-7").tap()
        let route = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "route-result-")).firstMatch
        XCTAssertTrue(route.waitForExistence(timeout: 15))
        XCTAssertTrue(route.label.lowercased().contains("bl27") || route.label.lowercased().contains("blue27"))
        capture("english-route-keypad-and-endpoints")
        button("Stops").tap()
        let field = app.textFields["transit-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10)); field.tap()
        if button("Clear search").exists { button("Clear search").tap() }
        field.typeText("Neihu Station")
        let stop = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "station-result-")).firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 20)); XCTAssertTrue(stop.label.lowercased().contains("neihu")); XCTAssertTrue(stop.label.contains("內湖"))
        capture("english-neihu-search-with-chinese-comparison")
    }
    func testEnglishNavigationHasAlightingTimeAndStopCount() {
        launch(["--test-language", "en", "--test-map-controls", "--preview-boarding-fixture", "--preview-cooperated-fixture", "--preview-onboard-time-fixture", "--usability-fixture"])
        XCTAssertTrue(button("boarding-vehicle-TEST-01").waitForExistence(timeout: 90))
        waitProbe("map-camera-state") { ($0["cameraMoving"] as? Bool) == false }
        capture("english-before-following")
        button("boarding-vehicle-TEST-01").press(forDuration: 0.15)
        waitProbe("map-camera-state") { !($0["selectedVehicle"] as? String ?? "").isEmpty && ($0["following"] as? Bool) == true }
        XCTAssertEqual(button("boarding-vehicle-TEST-01").value as? String, "Following")
        capture("english-following-before-boarding")
        button("journey-board").tap()
        let summary = app.staticTexts["journey-alighting-time"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        XCTAssertTrue(summary.label.contains("stops left")); XCTAssertTrue(summary.label.contains("min"))
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("TEST-01"))
        capture("english-onboard-bilingual-count-and-time")
        button("journey-ride-stops").tap()
        XCTAssertTrue(app.navigationBars["Upcoming stops"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Alight here"].exists)
        capture("english-upcoming-stops-with-chinese-signs")
        button("journey-stops-done").tap()
        XCTAssertTrue(app.navigationBars["Upcoming stops"].waitForNonExistence(timeout: 10))
        button("journey-options").tap()
        XCTAssertTrue(app.staticTexts["journey-duration-breakdown"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["journey-duration-breakdown"].label.contains("Remaining"))
        capture("english-onboard-trip-details")
    }
    func testEnglishBoardingWithoutSelectedPlateKeepsChineseAlightingName() {
        launch(["--test-language", "en", "--preview-boarding-fixture", "--preview-cooperated-fixture", "--usability-fixture"])
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 90)); button("journey-board").tap()
        XCTAssertTrue(button("journey-onboard-vehicle").waitForExistence(timeout: 10))
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("Choose"))
        XCTAssertTrue(app.staticTexts["市民敦化路口"].exists)
        XCTAssertTrue(button("journey-options").isHittable); XCTAssertTrue(button("journey-ride-stops").isHittable)
        capture("english-no-selected-bus-still-has-chinese-alighting-sign")
    }
    func testEnglishRealNeihuOptionsFitAndShowTravelWaitAndArrival() {
        launch(["--test-language", "en", "--test-map-controls", "--test-journey-selection", "--preview-neihu-planning", "--test-stand-at-origin"])
        // Planning begins after the first live poll, which took over a minute on a busy machine.
        XCTAssertTrue(firstOption.waitForExistence(timeout: 150))
        waitForConfirmedChoices()
        // The planning sheet previews one route; "All routes" opens the full list.
        if button("journey-all-options").exists { button("journey-all-options").tap() }
        XCTAssertTrue(firstOption.waitForExistence(timeout: 10))
        let options = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-option-"))
        XCTAssertGreaterThanOrEqual(options.count, 1)
        for index in 0..<min(3, options.count) { XCTAssertTrue(options.element(boundBy: index).isHittable, "The leading options fit without scrolling") }
        for index in 0..<options.count {
            let item = options.element(boundBy: index)
            let label = item.label.lowercased()
            XCTAssertTrue(label.contains("min") && label.contains("wait") && label.contains("arriv"), item.label)
            XCTAssertFalse(item.label.contains("候車"))
            XCTAssertNotNil(item.label.range(of: "[\\u3400-\\u9fff]", options: .regularExpression), "Every boarding/alighting pair keeps Chinese sign names")
        }
        capture("english-real-neihu-compact-options")
        selectOptionAndStart(firstOption)
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 10))
        capture("english-real-neihu-waiting-and-arrival")
    }
}

final class ContinuousGpsUsabilityTests: JourneyUsabilityTestBase {
    private func state() -> [String: Any] {
        guard let bytes = app.staticTexts["map-camera-state"].label.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [:] }
        return value
    }
    private func waitState(_ predicate: @escaping ([String: Any]) -> Bool) {
        let test = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.staticTexts["map-camera-state"].exists && predicate(self.state())
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [test], timeout: 90), .completed)
    }
    func testDenseFleetMovesAcrossWholeGPSIntervalsWithoutCatchUpBursts() {
        launch(["--test-map-controls", "--city-fleet-fixture", "--continuous-gps-fixture", "--usability-fixture"])
        waitState { ($0["fleetInput"] as? Int) == 2500 }
        button("city-fleet-toggle").tap()
        waitState {
            ($0["fleetModels"] as? Int) == 2500 &&
            ($0["fleetProbeSourceLongitude"] as? Double ?? 0) - ($0["fleetProbeLongitude"] as? Double ?? 0) > 0.000002
        }
        capture("continuous-2500-gps-before")
        var samples: [[String: Any]] = []
        for _ in 0..<14 {
            samples.append(state())
            Thread.sleep(forTimeInterval: 0.7)
        }
        let identity = samples.first?["fleetProbeID"] as? String
        var moving = 0, measured = 0
        for (a, b) in zip(samples, samples.dropFirst()) {
            XCTAssertEqual(b["fleetProbeID"] as? String, identity)
            let interval = (b["fleetProbeFrameTime"] as? Double ?? 0) - (a["fleetProbeFrameTime"] as? Double ?? 0)
            guard interval > 0 else { continue }
            let rate = ((b["fleetProbeLongitude"] as? Double ?? 0) - (a["fleetProbeLongitude"] as? Double ?? 0)) / interval
            XCTAssertGreaterThanOrEqual(rate, -0.0000001)
            XCTAssertLessThan(rate, 0.00004, "Received walking-pace GPS must not be replayed as a fast jump")
            if rate > 0.000001 { moving += 1 }
            measured += 1
            XCTAssertLessThanOrEqual(b["fleetProbeLongitude"] as? Double ?? 0, (b["fleetProbeSourceLongitude"] as? Double ?? 0) + 0.00000001)
            XCTAssertLessThanOrEqual(b["fleetProbeObservedAt"] as? Double ?? 0, b["fleetProbeSourceObservedAt"] as? Double ?? 0)
        }
        XCTAssertGreaterThan(measured, 8)
        XCTAssertGreaterThanOrEqual(Double(moving) / Double(max(1, measured)), 0.7,
            "The fleet should keep moving across the reporting interval rather than finish early and sit still")
        XCTAssertLessThan(state()["fleetEncodeP95Ms"] as? Double ?? 1000, 25)
        let data = try! JSONSerialization.data(withJSONObject: samples, options: [.sortedKeys])
        let trace = XCTAttachment(string: String(decoding: data, as: UTF8.self))
        trace.name = "continuous-gps-frame-samples"; trace.lifetime = .keepAlways; add(trace)
        capture("continuous-2500-gps-after")
    }
    func testActualOfficialFleetRefreshesWhileFollowingTheSamePhysicalBus() {
        launch(["--test-map-controls", "--preview-vehicle-route", "__live__"])
        waitState { ($0["pitch"] as? Double ?? 0) > 50 && !($0["vehicle"] as? String ?? "").isEmpty }
        let initial = state()
        // Following a bus uses the short tracking cadence (5–10 s by live settings), not the 15 s overview.
        XCTAssertLessThanOrEqual(initial["vehicleRefreshSeconds"] as? Double ?? 99, 10)
        XCTAssertFalse(app.staticTexts["2500 輛壓力測試資料"].exists)
        capture("continuous-official-following-before")
        waitState {
            ($0["gpsSourceUpdatedAt"] as? Double ?? 0) > (initial["gpsSourceUpdatedAt"] as? Double ?? 0) &&
            $0["vehicle"] as? String == initial["vehicle"] as? String && ($0["fleetModels"] as? Int ?? 0) > 0
        }
        capture("continuous-official-following-after")
        let update = XCTAttachment(string: String(describing: state()))
        update.name = "continuous-official-source-update"; update.lifetime = .keepAlways; add(update)
    }
}

final class AppearanceUsabilityTests: JourneyUsabilityTestBase {
    private var expectedDark: Bool { ProcessInfo.processInfo.environment["BUS_TEST_DARK"] == "true" }
    private func state() -> [String: Any] {
        guard let bytes = app.staticTexts["map-camera-state"].label.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [:] }
        return value
    }
    private func waitState(_ predicate: @escaping ([String: Any]) -> Bool) {
        let test = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.staticTexts["map-camera-state"].exists && predicate(self.state())
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [test], timeout: 90), .completed)
    }
    func testSystemAppearanceHomeRouteKeyboardAndStops() {
        launch(["--test-map-controls"])
        waitState { ($0["darkMode"] as? Bool) == self.expectedDark && ($0["fleetInput"] as? Int ?? 0) > 0 }
        capture("appearance-home")
        button("city-fleet-toggle").tap()
        waitState { ($0["cityMode"] as? Bool) == true && ($0["fleetModels"] as? Int ?? 0) > 0 }
        capture("appearance-city-flow")
        button("city-fleet-toggle").tap()
        button("路線").tap()
        XCTAssertTrue(button("route-key-3").waitForExistence(timeout: 20))
        button("route-key-3").tap(); button("route-key-0").tap(); button("route-key-7").tap()
        capture("appearance-route-keypad")
        let result = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "route-result-", "307")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 15)); result.tap()
        capture("appearance-route-stops")
    }
    func testInterchangeableVehicleTrackingAndOnboardFlow() {
        launch(["--test-map-controls", "--preview-boarding-fixture", "--preview-cooperated-fixture", "--usability-fixture"])
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 90))
        waitState { ($0["darkMode"] as? Bool) == self.expectedDark }
        let bus = button("boarding-vehicle-TEST-01")
        XCTAssertTrue(bus.waitForExistence(timeout: 20))
        capture("appearance-boarding-compatible-vehicles")
        bus.tap()
        waitState { ($0["pitch"] as? Double ?? 0) > 50 && !($0["vehicle"] as? String ?? "").isEmpty }
        capture("appearance-3d-following")
        button("journey-board").tap()
        XCTAssertTrue(button("journey-onboard-vehicle").waitForExistence(timeout: 15))
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("TEST-01"))
        capture("appearance-onboard")
        button("journey-ride-stops").tap()
        XCTAssertTrue(app.staticTexts["onboard-confirmed-plate"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["onboard-confirmed-plate"].label, "TEST-01")
        capture("appearance-onboard-stop-times")
    }
    func testConflictingTimesKeepOfficialArrivalAndTrackableVehiclePositions() {
        launch(["--test-map-controls", "--preview-boarding-fixture", "--preview-cooperated-fixture",
            "--preview-arrival-integrity", "--usability-fixture"])
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 90))
        waitState { ($0["darkMode"] as? Bool) == self.expectedDark }
        let uncertain = button("boarding-vehicle-TEST-01")
        XCTAssertTrue(uncertain.waitForExistence(timeout: 10))
        XCTAssertTrue(uncertain.label.contains("時間待確認"))
        XCTAssertFalse(uncertain.label.contains("約 1 分"))
        XCTAssertTrue(app.staticTexts["boarding-official-arrival"].label.contains("12 分"))
        XCTAssertTrue(app.staticTexts["官方下一班"].exists)
        capture("arrival-conflict-waiting")
        button("journey-all-vehicles").tap()
        XCTAssertTrue(button("journey-vehicles-done").waitForExistence(timeout: 10))
        capture("arrival-confidence-vehicle-list")
        // The underlying waiting screen contains the same vehicle. Scope to the presented List.
        let supported = app.collectionViews.buttons["boarding-vehicle-TEST-03"]
        if !supported.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(supported.isHittable)
        XCTAssertTrue(supported.label.contains("約") && supported.label.contains("分"),
            "A bus with continuous observed movement retains an individual arrival estimate")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "54 分")).firstMatch.exists)
        supported.tap()
        button("journey-vehicles-done").tap()
        waitState { ($0["pitch"] as? Double ?? 0) > 50 && !($0["vehicle"] as? String ?? "").isEmpty }
        capture("arrival-confidence-tracking")
        button("journey-board").tap()
        XCTAssertTrue(button("journey-onboard-vehicle").waitForExistence(timeout: 10))
        XCTAssertTrue(button("journey-onboard-vehicle").label.contains("TEST-03"))
        button("journey-ride-stops").tap()
        XCTAssertTrue(app.staticTexts["onboard-confirmed-plate"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["onboard-confirmed-plate"].label, "TEST-03")
        capture("arrival-confidence-onboard-stops")
    }
}

final class NoLocationUsabilityTests: JourneyUsabilityTestBase {
    func testManualOriginStillWorksWhenLocationIsDenied() throws {
        launch(["--test-journey-selection"])
        XCTAssertTrue(button("搜尋目的地").waitForExistence(timeout: 10)); button("搜尋目的地").tap()
        chooseNeihu()
        XCTAssertTrue(app.navigationBars["出發地"].waitForExistence(timeout: 20))
        capture("no-location-choose-origin")
        let field = app.textFields["journey-search-field"]
        field.tap(); field.typeText("臺北車站")
        let station = app.buttons.matching(NSPredicate(format:
            "(label BEGINSWITH %@ OR label BEGINSWITH %@) AND NOT (identifier BEGINSWITH %@)",
            "臺北車站", "台北車站", "journey-stations-")).firstMatch
        XCTAssertTrue(station.waitForExistence(timeout: 20)); station.tap()
        XCTAssertTrue(firstOption.waitForExistence(timeout: 60)); capture("manual-origin-routes")
        // The first route shown is still being checked, and one that turns out faster takes its place.
        waitForConfirmedChoices()
        selectOptionAndStart(firstOption)
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 5))
    }
}


final class ClearJourneyUsabilityTests: JourneyUsabilityTestBase {
    func camera() -> [String: Any] {
        let probe = app.staticTexts["map-camera-state"]
        guard probe.exists, let bytes = probe.label.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [:] }
        return value
    }
    func openSelectedSteps() {
        let id = app.staticTexts["journey-selected-state"].label
        let steps = button("journey-steps-" + id)
        XCTAssertTrue(steps.waitForExistence(timeout:10)); steps.tap()
    }
    func ready() -> [String: Any] {
        guard let data = app.staticTexts["journey-timing-state"].label.data(using: .utf8),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return state
    }
    func waitForChoices() {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.staticTexts["journey-timing-state"].exists && (self.ready()["checking"] as? Bool) == false &&
                !(self.ready()["options"] as? [[String: Any]] ?? []).isEmpty
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 160), .completed)
    }
    func testRealRouteChoicesOpenStepsAndReturnBeforeStarting() {
        launch(["--test-map-controls", "--test-journey-selection", "--preview-neihu-planning", "--test-stand-at-origin"])
        XCTAssertTrue(button("journey-all-options").waitForExistence(timeout: 90)); waitForChoices()
        button("journey-all-options").tap()
        let choices = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-option-"))
        XCTAssertTrue((1...3).contains(choices.count))
        let ids = (0..<choices.count).map { choices.element(boundBy: $0).identifier }
        for index in 0..<choices.count {
            let row = choices.element(boundBy: index)
            XCTAssertTrue(row.isHittable, "Compact alternatives must all be usable without scrolling")
            XCTAssertTrue(row.label.contains("分鐘") || row.label.contains("待確認"))
            XCTAssertFalse(row.label.contains("行程 47"))
        }
        capture("clear-real-route-choice-times")
        firstOption.tap(); openSelectedSteps()
        XCTAssertTrue(button("journey-start-navigation").waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["journey-destination-title"].exists)
        XCTAssertTrue(app.staticTexts["journey-walk-status-0"].label.contains("步行至"))
        XCTAssertTrue(app.staticTexts["journey-ride-time-0"].label.contains("站"))
        capture("clear-real-walk-bus-alight-steps")
        button("journey-back").tap(); button("journey-edit-destination").tap()
        XCTAssertTrue(app.textFields["journey-search-field"].waitForExistence(timeout: 10))
        button("journey-back").tap()
        openSelectedSteps()
        XCTAssertTrue(button("journey-start-navigation").waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["journey-destination-title"].exists, "Cancelling an edit returns to the same trip preview")
        button("journey-time-info").tap()
        // The best route is a bus or the metro, depending on the hour; each names its own source.
        let sources = ["一般車程估計", "依目前路線車流", "依近期站間紀錄", "依官方分時段車程", "依官方捷運站間車程"]
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label IN %@", sources)).firstMatch.waitForExistence(timeout: 5))
        capture("clear-real-time-sources")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.2)).tap()
        button("journey-back").tap()
        XCTAssertTrue(button("journey-all-options").waitForExistence(timeout: 10))
        XCTAssertTrue(button("journey-edit-origin").exists && button("journey-edit-destination").exists)
        capture("clear-compact-map-route-preview")
        if ids.count > 1 {
            let before = ready()["selected"] as? String
            let other = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-compare-")).firstMatch
            XCTAssertTrue(other.waitForExistence(timeout: 10)); other.tap()
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (self.ready()["selected"] as? String) != before
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 15), .completed)
            XCTAssertEqual(ready()["started"] as? Bool, false, "Comparing a map preview must not start navigation")
            capture("clear-second-route-preview-on-map")
            button("journey-compare-" + (before ?? "")).tap()
            let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (self.ready()["selected"] as? String) == before
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 15), .completed)
        }
        button("journey-all-options").tap()
        // Fresh YouBike counts can add a route while the steps are open. It joins below: what the rider
        // already saw stays, in the same order, and the recommendation stays on top.
        let after = (0..<choices.count).map { choices.element(boundBy: $0).identifier }
        XCTAssertEqual(after.filter(ids.contains), ids)
        XCTAssertEqual(after.first, ids.first)
        XCTAssertFalse(button("journey-start-navigation").exists)
        selectOptionAndStart(firstOption)
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 10))
        XCTAssertEqual(app.state, .runningForeground)
        // At some hours a bus from the street is the better trip; only a station has exits.
        if (camera()["selectedJourney"] as? String ?? "").hasPrefix("metro:") {
            let sign = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (self.camera()["exitSignsShown"] as? Int ?? 0) > 0
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [sign], timeout: 20), .completed,
                           "The exit to enter by stands on the map: " + String(describing: camera()))
        }
        sleep(1)
        capture("clear-real-start-walking-on-map")
        button("journey-options").tap()
        XCTAssertTrue(app.staticTexts["journey-destination-title"].waitForExistence(timeout: 10))
        button("journey-back").tap()
        XCTAssertTrue(button("journey-board").waitForExistence(timeout: 10))
    }
    /// The phone stands across town from the trip's start: nothing sets out on it, and one tap plans it from here.
    private func startsAcrossTown(english: Bool) {
        launch((english ? ["--test-language", "en"] : []) + ["--test-map-controls", "--test-journey-selection", "--preview-neihu-planning"])
        let language = english ? "en" : "zh"
        XCTAssertTrue(button("journey-all-options").waitForExistence(timeout: 90)); waitForChoices()
        let here = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-start-here-")).firstMatch
        let go = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-go-")).firstMatch
        XCTAssertTrue(here.waitForExistence(timeout: 15)); XCTAssertTrue(here.isHittable)
        XCTAssertGreaterThanOrEqual(here.frame.height, 44)
        XCTAssertFalse(go.exists, "A trip that starts across town is not set out on")
        capture("clear-away-\(language)-card")
        openSelectedSteps()
        XCTAssertTrue(button("journey-start-here").waitForExistence(timeout: 10))
        XCTAssertFalse(button("journey-start-navigation").exists)
        XCTAssertEqual(ready()["started"] as? Bool, false, "A preview does not start navigation")
        capture("clear-away-\(language)-steps")
        button("journey-start-here").tap()
        XCTAssertTrue(go.waitForExistence(timeout: 120), "Planned from here, the trip can be set out on")
        XCTAssertFalse(here.exists)
        XCTAssertEqual(ready()["started"] as? Bool, false, "Planning again leaves the choice of route to the rider")
        waitForChoices()
        capture("clear-away-\(language)-planned-from-here")
        go.tap()
        XCTAssertTrue(button("journey-more").waitForExistence(timeout: 15))
        XCTAssertEqual(ready()["started"] as? Bool, true)
    }
    func testTripAcrossTownIsPreviewedOrPlannedFromHere() { startsAcrossTown(english: false) }
    func testEnglishTripAcrossTownIsPreviewedOrPlannedFromHere() { startsAcrossTown(english: true) }
    func testEnglishChoicesAndStepsRetainChineseSignNames() {
        launch(["--test-language", "en", "--test-map-controls", "--test-journey-selection", "--preview-neihu-planning", "--test-stand-at-origin"])
        XCTAssertTrue(button("journey-all-options").waitForExistence(timeout: 90)); waitForChoices()
        button("journey-all-options").tap()
        XCTAssertTrue(firstOption.waitForExistence(timeout: 10)); XCTAssertTrue(firstOption.isHittable)
        XCTAssertTrue(firstOption.label.lowercased().contains("min"))
        XCTAssertTrue(firstOption.label.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) })
        capture("clear-english-route-choices")
        firstOption.tap(); openSelectedSteps()
        XCTAssertTrue(button("journey-start-navigation").waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["journey-walk-status-0"].label.contains("Walk"))
        XCTAssertTrue(app.staticTexts["內湖"].exists || app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "內湖")).firstMatch.exists)
        capture("clear-english-bilingual-steps")
        button("journey-back").tap()
        XCTAssertTrue(button("journey-all-options").waitForExistence(timeout: 10))
        capture("clear-english-compact-map-preview")
        button("journey-all-options").tap()
        XCTAssertTrue(firstOption.waitForExistence(timeout: 10))
    }
}

final class ZoomPerformanceUsabilityTests: JourneyUsabilityTestBase {
    var map: XCUIElement { app.descendants(matching: .any).matching(identifier: "native-map").firstMatch }
    func state() -> [String: Any] {
        let value = app.staticTexts["map-camera-state"].label
        guard let bytes = value.data(using: .utf8),
              let result = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [:] }
        return result
    }
    func wait(_ condition: @escaping ([String: Any]) -> Bool) {
        let test = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition(self.state()) }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [test], timeout: 90), .completed)
    }
    func profile(_ mode: String, cycles: Int = 2) -> [String: Any] {
        button("zoom-probe-" + mode).press(forDuration: 0.15)
        wait { $0["zoomMode"] as? String == mode && $0["zoomStyleReady"] as? Bool == true }
        Thread.sleep(forTimeInterval: 2)
        button("zoom-probe-begin").press(forDuration: 0.15)
        wait { ($0["zoomPerformance"] as? [String: Any])?["complete"] as? Bool == false }
        for _ in 0..<cycles {
            map.pinch(withScale: 1.85, velocity: 0.8)
            map.pinch(withScale: 1 / 1.85, velocity: -0.8)
        }
        let a = map.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.55))
        let b = map.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.6))
        a.press(forDuration: 0.1, thenDragTo: b, withVelocity: .slow, thenHoldForDuration: 0.1)
        b.press(forDuration: 0.1, thenDragTo: a, withVelocity: .slow, thenHoldForDuration: 0.1)
        map.rotate(.pi / 6, withVelocity: 0.6)
        map.rotate(-.pi / 6, withVelocity: -0.6)
        button("zoom-probe-end").press(forDuration: 0.15)
        wait { ($0["zoomPerformance"] as? [String: Any])?["complete"] as? Bool == true }
        let result = state()["zoomPerformance"] as? [String: Any] ?? [:]
        XCTAssertEqual(result["mode"] as? String, mode)
        XCTAssertGreaterThan(result["render_callbacks"] as? Int ?? 0, 10)
        XCTAssertGreaterThan((result["max_zoom"] as? Double ?? 0) - (result["min_zoom"] as? Double ?? 0), 0.6)
        let data = try! JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted])
        let attachment = XCTAttachment(string: String(decoding: data, as: UTF8.self))
        attachment.name = "zoom-performance-" + mode; attachment.lifetime = .keepAlways; add(attachment)
        capture("zoom-street-" + mode)
        return result
    }
    func testStreetZoomLayerCosts() {
        launch(["--test-map-controls", "--test-zoom-performance"])
        wait { ($0["zoom"] as? Double ?? 0) > 17 && ($0["fleetInput"] as? Int ?? 0) > 0 }
        // Warm the same vector tiles first; every mode reuses this installed app and cache.
        map.pinch(withScale: 1.85, velocity: 0.8)
        map.pinch(withScale: 1 / 1.85, velocity: -0.8)
        var reports: [[String: Any]] = []
        for mode in ["baseline", "no-poi", "old-labels", "no-text", "no-3d", "no-bus", "light-tick", "baseline"] {
            reports.append(profile(mode))
        }
        let data = try! JSONSerialization.data(withJSONObject: reports, options: [.sortedKeys, .prettyPrinted])
        let all = XCTAttachment(string: String(decoding: data, as: UTF8.self))
        all.name = "zoom-performance-comparison"; all.lifetime = .keepAlways; add(all)
    }
    func testLiveBusZoomAndReturn() {
        launch(["--test-map-controls", "--test-zoom-performance", "--preview-vehicle-route", "__live__"])
        wait { !($0["vehicle"] as? String ?? "").isEmpty && ($0["zoom"] as? Double ?? 0) > 17 }
        capture("zoom-following-before")
        _ = profile("baseline", cycles: 3)
        button("關閉選取").press(forDuration: 0.15)
        wait { ($0["vehicle"] as? String ?? "") == "" }
        XCTAssertEqual(app.state, .runningForeground)
        capture("zoom-following-returned")
    }
    func testBoundedPlacesImproveFlatAndThreeDimensionalZoom() {
        launch(["--test-map-controls", "--test-zoom-performance"])
        wait { ($0["placeLabels"] as? [String: Any])?["bounded"] as? Bool == true &&
            (($0["placeLabels"] as? [String: Any])?["count"] as? Int ?? 0) > 0 }
        capture("zoom-fixed-place-design-before")
        var reports: [[String: Any]] = []
        for view in ["flat-view", "3d-view"] {
            button("zoom-probe-" + view).press(forDuration: 0.15)
            wait { abs(($0["pitch"] as? Double ?? -100) - (view == "3d-view" ? 57 : 0)) < 1 }
            let fixed = profile("baseline")
            let places = state()["placeLabels"] as? [String: Any] ?? [:]
            XCTAssertEqual(places["bounded"] as? Bool, true)
            XCTAssertLessThanOrEqual(places["count"] as? Int ?? 1000, 96)
            let legacy = profile("legacy-poi")
            let fixedTime = (fixed["map_encoding"] as? [String: Any])?["median_ms"] as? Double ?? 10000
            let legacyTime = (legacy["map_encoding"] as? [String: Any])?["median_ms"] as? Double ?? 0
            XCTAssertGreaterThan(legacyTime, 10)
            XCTAssertLessThan(fixedTime, legacyTime * 0.5, "Nearby place selection must remove at least half the measured rendering work")
            reports.append(["view": view, "fixed": fixed, "legacy": legacy, "places": places])
            _ = profile("baseline", cycles: 1)
        }
        let bytes = try! JSONSerialization.data(withJSONObject: reports, options: [.sortedKeys, .prettyPrinted])
        let comparison = XCTAttachment(string: String(decoding: bytes, as: UTF8.self))
        comparison.name = "zoom-fixed-comparison"; comparison.lifetime = .keepAlways; add(comparison)
    }
    func testTappedPlaceOpensACardAndStartsATrip() {
        launch(["--test-map-controls"])
        wait { $0["placeX"] is Double && $0["placeY"] is Double }
        let target = state()
        let x = target["placeX"] as? Double ?? 0, y = target["placeY"] as? Double ?? 0
        map.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).tap()
        XCTAssertTrue(button("place-card-route").waitForExistence(timeout: 15))
        XCTAssertFalse((state()["tappedPlace"] as? String ?? "").isEmpty)
        capture("place-card")
        button("place-card-route").tap()
        XCTAssertTrue(app.navigationBars["路線"].waitForExistence(timeout: 20))
        capture("place-card-route")
    }
    func testBoundedPlacesRetainEnglishNamesAndTheme() {
        launch(["--test-map-controls", "--test-language", "en"])
        wait { (($0["placeLabels"] as? [String: Any])?["count"] as? Int ?? 0) > 0 }
        XCTAssertEqual(state()["language"] as? String, "en")
        XCTAssertEqual(state()["darkMode"] as? Bool, ProcessInfo.processInfo.environment["BUS_TEST_DARK"] == "true")
        let labels = state()["placeLabels"] as? [String: Any] ?? [:]
        XCTAssertLessThanOrEqual(labels["count"] as? Int ?? 1000, 96)
        capture("zoom-fixed-english-place-design")
    }
}

/// Measures planning on the real network: when the transit search finishes, when the first
/// checked choice appears, when every walk is confirmed, and how the Apple Maps request budget
/// was spent. The numbers are printed (STREET_TIMING) and attached for comparison between builds.
final class StreetTimingUsabilityTests: JourneyUsabilityTestBase {
    private func state() -> [String: Any] {
        guard let bytes = app.staticTexts["journey-timing-state"].label.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [:] }
        return value
    }
    private func measure(_ name: String, _ arguments: [String]) {
        launch(["--test-journey-selection", "--test-map-controls"] + arguments)
        let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard self.app.staticTexts["journey-timing-state"].exists else { return false }
            let value = self.state()
            return (value["timeline"] as? [String: Any])?["checked_ms"] != nil
        }, object: nil)
        let finished = XCTWaiter.wait(for: [done], timeout: 420) == .completed
        let value = state()
        let options = value["options"] as? [[String: Any]] ?? []
        let summary: [String: Any] = ["case": name, "finished": finished, "timeline": value["timeline"] ?? [:],
            "streets": value["streets"] ?? [:], "options": options.count,
            "verified": options.filter { $0["verified"] as? Bool == true }.count]
        let text = (try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? ""
        print("STREET_TIMING " + text)
        let report = XCTAttachment(string: text); report.name = "street-timing-" + name; report.lifetime = .keepAlways; add(report)
        capture("street-timing-" + name)
        XCTAssertTrue(finished, "Every walk of the plan should be confirmed")
        XCTAssertGreaterThan(options.count, 0)
    }
    func testNeihuToZhongxiaoFuxing() { measure("neihu", ["--preview-neihu-planning"]) }
    func testNearbyTaipei101() { measure("taipei101", ["--preview-destination", "台北101"]) }
    func testLongTripToTamsuiOldStreet() { measure("tamsui", ["--preview-destination", "淡水老街"]) }
}

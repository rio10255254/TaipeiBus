import XCTest

final class MixedRouteMenuUsabilityTests: JourneyUsabilityTestBase {
    override func tearDownWithError() throws {
        let shot = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
        shot.name = "mixed-menu-final-screen";shot.lifetime = .keepAlways;add(shot)
    }
    private func requireRouteMenu() -> Bool {
        if button("journey-all-options").waitForExistence(timeout:120) { return true }
        let probe = app.staticTexts["journey-timing-state"]
        print("ROUTE_MENU_START_STATE " + (probe.exists ? probe.label : "state unavailable"))
        let shot = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
        shot.name = "mixed-menu-entry-missing";shot.lifetime = .keepAlways;add(shot)
        XCTFail("Route menu was not presented after the fixture loaded")
        return false
    }
    private func state() -> [String:Any] {
        guard let data = app.staticTexts["journey-timing-state"].label.data(using:.utf8),
              let value = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return [:] }
        return value
    }
    private func camera() -> [String:Any] {
        guard let data = app.staticTexts["map-camera-state"].label.data(using:.utf8),
              let value = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return [:] }
        return value
    }
    /// Opens a route of the list in place; the one already open has no closed row to tap.
    private func open(_ id: String) {
        if button("journey-go-"+id).exists { return }
        XCTAssertTrue(button("journey-compare-"+id).waitForExistence(timeout:10))
        // Often the first touch of a launch, which the simulator may take back; the log tells that from a deaf row.
        XCTAssertTrue(tapMiddle("journey-compare-"+id, leadsTo:"journey-go-"+id), app.staticTexts["touch-log"].label)
    }
    /// The first touch of a launch: one the log proves the simulator took back is given once more, any other fails.
    private func firstTap(_ id: String, leadsTo next: String, line: UInt = #line) {
        XCTAssertTrue(button(id).isHittable, id + " can be tapped", line: line)
        XCTAssertTrue(tapMiddle(id, leadsTo: next), app.staticTexts["touch-log"].label, line: line)
    }
    private func waitFor(_ description: String, _ condition: @escaping () -> Bool) {
        let item = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in condition() }, object:nil)
        let result = XCTWaiter.wait(for:[item],timeout:30)
        if result == .completed { return }
        // On a slow simulator one reading of the screen can take all of the thirty seconds: look once more before giving up.
        if condition() { return }
        print("JOURNEY_WAIT_STATE \(state())"); capture("mixed-state-wait-timeout")
        XCTFail(description)
    }
    private func readySuggestionState() -> [String:Any] {
        // The debug timeline can still show the preceding frame when the new button
        // first becomes accessible. Read one coherent, started journey before saving IDs.
        var last: [String:Any] = [:]
        let deadline = Date().addingTimeInterval(30)
        repeat {
            let value = self.state()
            last = value
            if value["started"] as? Bool == true, !(value["selected"] as? String ?? "").isEmpty,
               !(value["suggestion"] as? String ?? "").isEmpty { return value }
            RunLoop.current.run(until:Date().addingTimeInterval(0.2))
        } while Date() < deadline
        print("JOURNEY_SUGGESTION_STATE \(last)")
        capture("mixed-suggestion-state-timeout")
        XCTFail("The proposed and active routes are both ready; last state: \(last)")
        return last
    }
    private func verifyMenu(english: Bool) {
        var args = ["--preview-mixed-planning","--usability-fixture","--test-map-controls","--test-journey-selection"]
        if english { args += ["--test-language","en"] }
        launch(args)
        XCTAssertTrue(button("journey-all-options").waitForExistence(timeout:120))
        XCTAssertFalse(app.buttons["返回地圖"].exists)
        XCTAssertFalse(app.buttons["Back to map"].exists)
        XCTAssertFalse(button("journey-options").exists)
        let initial = state(), options = initial["options"] as? [[String:Any]] ?? []
        XCTAssertEqual(options.count,3)
        XCTAssertTrue(options.contains { Set($0["modes"] as? [String] ?? []) == Set(["bus","metro"]) })
        XCTAssertTrue(options.contains { Set($0["modes"] as? [String] ?? []) == Set(["metro"]) })
        XCTAssertTrue(options.contains { Set($0["modes"] as? [String] ?? []) == Set(["bus"]) })
        for index in options.indices {
            let id = options[index]["id"] as? String ?? ""
            open(id)
            waitFor("Map selection follows the opened route") { self.state()["selected"] as? String == id }
            waitFor("The complete route fills the unobstructed map") {
                guard let frame = self.camera()["routeFraming"] as? [String:Any] else { return false }
                return self.camera()["cameraMoving"] as? Bool == false && frame["inside"] as? Bool == true &&
                    max(frame["widthUsage"] as? Double ?? 0, frame["heightUsage"] as? Double ?? 0) > 0.72
            }
            XCTAssertEqual(state()["started"] as? Bool,false)
            XCTAssertEqual(camera()["nearbyStationsVisible"] as? Bool,false,
                "Unrelated nearby station markers must not cover the inspected journey")
            XCTAssertEqual(camera()["waypointOverlapAllowed"] as? Bool,false,
                "Intermediate stops must avoid overlapping at overview zoom")
            XCTAssertTrue(button("journey-go-"+id).isHittable)
            XCTAssertTrue(button("journey-steps-"+id).isHittable)
            XCTAssertLessThan(button("journey-go-"+id).frame.maxY, button("journey-all-options").frame.minY,
                              "Go belongs to the visible route card, above the comparison footer")
            capture("mixed-menu-\(english ? "en" : "zh")-option-\(index)")
        }
        let mixedID = options[0]["id"] as? String ?? ""
        open(mixedID)
        waitFor("Mixed route remains selected") { self.state()["selected"] as? String == mixedID }
        button("journey-steps-"+mixedID).tap()
        XCTAssertTrue(button("journey-start-navigation").waitForExistence(timeout:10))
        XCTAssertTrue(app.staticTexts["journey-ride-time-0"].exists)
        XCTAssertTrue(app.staticTexts["journey-ride-time-1"].exists)
        XCTAssertEqual(state()["started"] as? Bool,false)
        capture("mixed-menu-\(english ? "en" : "zh")-steps")
        button("journey-back").tap()
        XCTAssertTrue(button("journey-all-options").waitForExistence(timeout:10))
        XCTAssertEqual(state()["selected"] as? String,mixedID)
        XCTAssertEqual(state()["started"] as? Bool,false)
        button("journey-all-options").tap()
        let row = button("journey-option-"+(options[1]["id"] as? String ?? ""))
        XCTAssertTrue(row.waitForExistence(timeout:10)); row.tap()
        XCTAssertTrue(button("journey-all-options").waitForExistence(timeout:10))
        XCTAssertFalse(button("journey-start-navigation").exists)
        XCTAssertEqual(state()["started"] as? Bool,false)
        button("journey-close").tap()
        XCTAssertTrue(button("home-destination-search").waitForExistence(timeout:10))
        XCTAssertFalse(button("journey-go-"+mixedID).exists)
        XCTAssertFalse(button("journey-board").exists)
        capture("mixed-menu-closed")
    }
    /// The microphone would not open on a real trip, and the panel closed with nowhere to write.
    func testAMicrophoneThatWillNotOpenLeavesAPlaceToWrite() {
        launch(["--preview-mixed-planning","--preview-journey-suggestion","--usability-fixture","--test-journey-selection","--test-map-controls","--test-microphone-fails"])
        let ask = button("voice-chat-navigation")
        XCTAssertTrue(ask.waitForExistence(timeout:120))
        let field = app.textFields["voice-chat-field"]
        // The first touch of a fresh simulator at times never reaches the app; the touch log tells that apart.
        XCTAssertTrue(tapMiddle("voice-chat-navigation", shows:field, timeout:20), app.staticTexts["touch-log"].label)
        XCTAssertTrue(app.staticTexts["voice-chat-problem"].exists)
        XCTAssertFalse(button("voice-chat-type").exists)
        capture("voice-microphone-problem")
        field.tap(); field.typeText("還要多久")
        XCTAssertTrue(button("voice-chat-send").waitForExistence(timeout:5))
        XCTAssertTrue(field.isHittable, "The keyboard must not cover the line")
        capture("voice-writing")
        XCTAssertTrue(tapMiddle("voice-chat-send", dismisses:button("voice-chat-send")), app.staticTexts["touch-log"].label)
        // No server in this check: the answer says so, and the line comes back for another question.
        waitFor("The line returns after an answer") { self.app.staticTexts["voice-chat-caption"].exists && field.exists }
        XCTAssertFalse(app.staticTexts["voice-chat-problem"].exists)
        capture("voice-after-writing")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "The edge of the line opens the keyboard too")
        button("voice-chat-talk").tap()
        XCTAssertTrue(app.staticTexts["voice-chat-problem"].waitForExistence(timeout:20), "Speaking again tries the microphone again")
        button("voice-chat-close").tap()
        waitFor("The panel closes") { !field.exists }
        XCTAssertEqual(state()["started"] as? Bool,true)
    }
    /// Walking to a place said only 「走到…」 while the corner to take was known.
    func testTheNextCornerLeadsTheWalk() {
        launch(["--preview-walking-guidance","--test-turns","60,260,640","--test-map-controls"])
        let turn = app.staticTexts["walking-turn"]
        func shows(_ words: String) -> Bool { turn.exists && turn.label.contains(words) }
        let first = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in shows("140 m") }, object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[first],timeout:120), .completed, turn.exists ? turn.label : "no corner")
        XCTAssertTrue(shows("右轉到長春路"), turn.label)
        XCTAssertEqual(camera()["walkingAboveBuildings"] as? Bool, true)
        XCTAssertTrue(app.staticTexts["walking-live-status"].label.contains("640 m"), app.staticTexts["walking-live-status"].label)
        XCTAssertTrue(button("journey-arrive").isHittable)
        capture("walk-first-corner")
        let second = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in shows("左轉到建國北路") }, object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[second],timeout:80), .completed, turn.exists ? turn.label : "no corner")
        capture("walk-second-corner")
        let last = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in !turn.exists && self.app.staticTexts["走到「牛肉火鍋」"].exists }, object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[last],timeout:80), .completed, "After the last corner only the place is left")
        capture("walk-no-corner-left")
        button("journey-arrive").tap()
        XCTAssertTrue(button("完成").waitForExistence(timeout:10))
    }
    func testMixedRoutesShareOneMenuAndFillTheMap() { verifyMenu(english:false) }
    func testEnglishMixedRoutesKeepTheSameFlow() { verifyMenu(english:true) }
    func testJourneyAlternativeIsOptionalAndBoardingKeepsTheChosenRoute() {
        launch(["--preview-mixed-planning","--preview-journey-suggestion","--usability-fixture","--test-journey-selection","--test-map-controls"])
        let dismiss = button("journey-alternative-dismiss")
        XCTAssertTrue(dismiss.waitForExistence(timeout:120))
        let initial = readySuggestionState(), selected = initial["selected"] as? String
        XCTAssertEqual(initial["route_panel_open"] as? Bool,false)
        // One sample can land just before the next fix under a loaded runner, where the newest
        // fix has been over 20 s old; the fixture is healthy when one younger than 12 s shows
        // up (the app's own suggestion gate is 20 s).
        let fresh = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in
            (self.camera()["userFixAge"] as? Double ?? .infinity) < 12 }, object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[fresh],timeout:30),.completed,
                       "The stationary sensor fixture must keep sending fresh fixes (last age \(camera()["userFixAge"] ?? "none"))")
        XCTAssertGreaterThanOrEqual(dismiss.frame.width,44);XCTAssertGreaterThanOrEqual(dismiss.frame.height,44)
        XCTAssertTrue(app.staticTexts["journey-alternative-boarding"].label.contains("上車"), "A quicker route says where to board it")
        capture("journey-alternative-optional")
        XCTAssertTrue(tapMiddle("journey-alternative-dismiss", dismisses: dismiss))
        waitFor("Dismiss keeps navigation and the selected route") {
            let value = self.state()
            return value["suggestion"] as? String == "" && value["selected"] as? String == selected &&
                value["started"] as? Bool == true
        }
        XCTAssertFalse(button("journey-alternative-accept").exists)
        XCTAssertTrue(button("journey-board").isHittable);button("journey-board").tap()
        waitFor("Boarding proceeds with the original route") {
            self.state()["step"] as? Int == 1 && self.state()["selected"] as? String == selected
        }
        capture("journey-alternative-dismissed-boarded")
    }
    func testEnglishJourneyAlternativeChangesOnlyAfterSwitchIsTapped() {
        launch(["--preview-mixed-planning","--preview-journey-suggestion","--usability-fixture","--test-journey-selection","--test-language","en"])
        let accept = button("journey-alternative-accept")
        XCTAssertTrue(accept.waitForExistence(timeout:120))
        let initial = readySuggestionState(), proposed = initial["suggestion"] as? String ?? ""
        XCTAssertFalse(proposed.isEmpty);XCTAssertNotEqual(initial["selected"] as? String,proposed)
        XCTAssertEqual(accept.label,"Switch");XCTAssertTrue(accept.isHittable)
        capture("journey-alternative-en-before-switch")
        XCTAssertTrue(tapMiddle("journey-alternative-accept", dismisses: accept))
        waitFor("Only an explicit tap replaces the remaining trip") {
            let value = self.state()
            return value["selected"] as? String == proposed && value["started"] as? Bool == true &&
                value["suggestion"] as? String == "" && value["step"] as? Int == 0
        }
        XCTAssertEqual(state()["route_panel_open"] as? Bool,false)
        XCTAssertFalse(button("journey-alternative-accept").exists)
        capture("journey-alternative-en-after-switch")
    }
    func testLateRecommendationMovesFirstWhileTheInspectedPageAndMapRemainSelected() {
        launch(["--preview-mixed-planning","--preview-late-recommendation","--usability-fixture","--test-journey-selection","--test-map-controls"])
        guard requireRouteMenu() else { return }
        let inspected=state()["selected"] as? String ?? ""
        XCTAssertFalse(inspected.isEmpty)
        let place=button("journey-go-"+inspected).frame.minY
        waitFor("Later recommendation belongs first in the comparison") {
            let choices=self.state()["options"] as? [[String:Any]] ?? []
            return choices.count > 1 && choices.first?["label"] as? String == "推薦"
                && choices.first?["id"] as? String != inspected
        }
        let choices=state()["options"] as? [[String:Any]] ?? []
        let recommended=choices.first?["id"] as? String ?? ""
        XCTAssertEqual(state()["selected"] as? String,inspected)
        XCTAssertEqual(state()["started"] as? Bool,false)
        XCTAssertTrue(button("journey-go-"+inspected).isHittable,"Reordering cannot switch the visible card under the reader")
        RunLoop.current.run(until:Date().addingTimeInterval(1))
        XCTAssertEqual(button("journey-go-"+inspected).frame.minY,place,accuracy:2,
                       "Nothing slides under the finger of a rider who has picked a route: Go would stand where Steps was")
        waitFor("The better route lights up without taking the card") { self.state()["better"] as? String == recommended }
        let totals = Dictionary(uniqueKeysWithValues:choices.map { ($0["id"] as? String ?? "",$0["total"] as? Double ?? 0) })
        let saved = Int(ceil((totals[inspected] ?? 0)/60)) - Int(ceil((totals[recommended] ?? 0)/60))
        XCTAssertTrue(button("journey-compare-"+recommended).label.contains("快 \(saved) 分"),
                      "The gain equals the difference between the two times shown: \(button("journey-compare-"+recommended).label)")
        XCTAssertTrue(button("journey-compare-"+recommended).isHittable)
        XCTAssertFalse(button("journey-refresh-options").exists, "One hint, on the route itself")
        capture("mixed-late-recommendation-keeps-preview")
        firstTap("journey-steps-"+inspected, leadsTo:"journey-start-navigation")
        XCTAssertTrue(button("journey-better-route").waitForExistence(timeout:10), "Reading the steps does not turn the better route down")
        button("返回路線").tap()
        XCTAssertTrue(button("journey-compare-"+recommended).waitForExistence(timeout:10))
        XCTAssertEqual(state()["selected"] as? String,inspected)
        XCTAssertEqual(state()["better"] as? String,recommended)
        open(recommended)
        waitFor("Its row opens the recommendation") { self.state()["selected"] as? String == recommended }
        XCTAssertEqual(state()["better"] as? String,"")
        XCTAssertTrue(button("journey-go-"+recommended).isHittable)
        XCTAssertEqual(state()["started"] as? Bool,false)
        capture("mixed-late-recommendation-first")
    }
    private func checkUntouchedCard(_ language: String) {
        launch(["--preview-mixed-planning","--preview-late-untouched","--usability-fixture","--test-journey-selection","--test-map-controls","--test-language",language])
        guard requireRouteMenu() else { return }
        // The app keeps note of the change: a busy machine may take longer over its first look than the change takes.
        waitFor("The recommendation takes the card nobody has touched, and says what it gains") {
            let value=self.state(), choices=value["options"] as? [[String:Any]] ?? []
            guard let recommended=choices.first?["id"] as? String, let change=(value["promotions"] as? [[String:String]])?.last,
                  let first=change["from"], !first.isEmpty, first != recommended else { return false }
            return value["selected"] as? String == recommended && change["to"] == recommended && change["gain"]?.isEmpty == false
        }
        capture("mixed-untouched-promoted-"+language)
        let recommended=state()["selected"] as? String ?? ""
        waitFor("The announcement settles by itself") { self.state()["promoted"] as? String == "" }
        XCTAssertEqual(state()["selected"] as? String,recommended)
        XCTAssertEqual(state()["started"] as? Bool,false)
        XCTAssertTrue(button("journey-go-"+recommended).isHittable)
        capture("mixed-untouched-settled-"+language)
    }
    func testUntouchedCardMovesToTheRecommendationAndSaysSo() { checkUntouchedCard("zh-Hant") }
    func testEnglishUntouchedCardMovesToTheRecommendationAndSaysSo() { checkUntouchedCard("en") }
    func testBetterRouteFoundWhileReadingTheStepsIsOfferedThere() {
        launch(["--preview-mixed-planning","--preview-late-recommendation","--usability-fixture","--test-journey-selection","--test-map-controls"])
        guard requireRouteMenu() else { return }
        let inspected=state()["selected"] as? String ?? ""
        XCTAssertTrue(tapMiddle("journey-steps-"+inspected,leadsTo:"journey-start-navigation"))
        let offer=button("journey-better-route")
        XCTAssertTrue(offer.waitForExistence(timeout:30))
        XCTAssertEqual(state()["selected"] as? String,inspected)
        XCTAssertTrue(button("journey-start-navigation").isHittable)
        capture("mixed-better-route-on-steps")
        let recommended=state()["better"] as? String ?? ""
        offer.tap()
        waitFor("Only the tap changes the route") { self.state()["selected"] as? String == recommended }
        XCTAssertEqual(state()["started"] as? Bool,false)
        capture("mixed-better-route-accepted")
    }
    func testOtherReasonableRoutesRemainAvailableBeyondTheCompactCarousel() {
        launch(["--preview-mixed-planning","--preview-many-options","--usability-fixture","--test-journey-selection"])
        guard requireRouteMenu() else { return }
        let options = state()["options"] as? [[String:Any]] ?? []
        XCTAssertGreaterThan(options.count,5)
        XCTAssertLessThanOrEqual(app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","journey-compare-")).count,2,"The card weighs a few; the rest are one tap away")
        capture("mixed-more-options-compact")
        firstTap("journey-all-options", leadsTo:"journey-option-"+(options.first?["id"] as? String ?? ""))
        let last = options.last?["id"] as? String ?? ""
        let row = button("journey-option-"+last)
        let list = app.scrollViews.firstMatch
        // A row peeking above the home indicator reports hittable, but a tap there belongs to the
        // system gesture. Scroll until the whole row sits clear of the bottom edge, as a rider would.
        func clear() -> Bool { row.exists && row.isHittable && row.frame.maxY <= list.frame.maxY - 44 }
        for _ in 0..<8 where !clear() { list.swipeUp() }
        XCTAssertTrue(clear(),"The last reasonable route can be scrolled fully into view");capture("mixed-more-options-full-list");row.tap()
        XCTAssertTrue(button("journey-go-"+last).waitForExistence(timeout:10))
        XCTAssertEqual(state()["selected"] as? String,last)
        XCTAssertEqual(state()["started"] as? Bool,false)
        XCTAssertLessThanOrEqual(app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","journey-compare-")).count,2,"The card weighs a few; the rest are one tap away")
        capture("mixed-more-options-selected")
        button("journey-go-"+last).tap()
        waitFor("Go starts the explicitly shown route") { self.state()["started"] as? Bool == true }
        XCTAssertEqual(state()["selected"] as? String,last)
    }
    func testUberIsOneTapAwayAndTheTripIsUnderWayOnReturn() { verifyRide(english:false) }
    func testUberIsOneTapAwayInEnglish() { verifyRide(english:true) }
    /// Chosen beside the routes, asked for in Uber, and followed until the rider is there.
    private func verifyRide(english: Bool) {
        let name = english ? "en" : "zh"
        launch(["--preview-mixed-planning","--preview-taxi","--usability-fixture","--test-journey-selection"] + (english ? ["--test-language","en"] : ["--test-uber-installed"]))
        guard requireRouteMenu() else { return }
        XCTAssertEqual((state()["options"] as? [[String:Any]] ?? []).count,5)
        // The car waits below the routes; it is not one of them until it is chosen.
        let chip = button("journey-taxi")
        XCTAssertTrue(chip.waitForExistence(timeout:10))
        XCTAssertFalse(button("journey-compare-taxi").exists)
        XCTAssertGreaterThanOrEqual(chip.frame.minX, button("journey-all-options").frame.maxX - 1, "The two stand beside each other")
        XCTAssertLessThanOrEqual(chip.frame.maxX, app.frame.maxX)
        XCTAssertTrue(chip.label.contains("NT$") || chip.label.contains("元"), chip.label)
        capture("taxi-\(name)-chip")
        firstTap("journey-taxi", leadsTo:"journey-call-taxi")
        XCTAssertEqual(state()["selected"] as? String,"taxi")
        XCTAssertFalse(chip.exists)
        capture("taxi-\(name)-card")
        button("journey-steps-taxi").tap()
        XCTAssertTrue(button("journey-aboard").waitForExistence(timeout:10), "A car from the street needs no call")
        XCTAssertFalse(button("journey-start-navigation").exists)
        button("journey-time-info").tap()
        XCTAssertTrue(app.descendants(matching:.any)["journey-time-component-driving"].firstMatch.waitForExistence(timeout:5))
        XCTAssertFalse(app.descendants(matching:.any)["journey-time-component-walking"].firstMatch.exists, "A drive is not a walk")
        button("journey-time-close").tap()
        capture("taxi-\(name)-steps")
        // Where the phone has Uber the button below names it, and the row offers the others; without it one button leads to all.
        XCTAssertEqual(button("journey-drive-0").exists, !english)
        button(english ? "journey-call-taxi" : "journey-drive-0").tap()
        XCTAssertTrue(button("taxi-uber").waitForExistence(timeout:10))
        XCTAssertTrue(button("taxi-driver-card").exists)
        capture("taxi-\(name)-call")
        // The simulator has no Uber: its store page opens in Safari instead, and the rider comes back from there.
        button("taxi-uber").tap()
        // Asked of the app that takes over: an app following a trip may go on being reported as in front behind it.
        XCTAssertTrue(XCUIApplication(bundleIdentifier:"com.apple.mobilesafari").wait(for:.runningForeground,timeout:30), "Uber opens outside the app")
        app.activate()
        if english {
            // Without Uber nothing has been called yet, so nothing has started.
            XCTAssertTrue(button("taxi-close").waitForExistence(timeout:10))
            XCTAssertEqual(state()["started"] as? Bool,false)
            button("taxi-close").tap()
            XCTAssertTrue(button("journey-aboard").waitForExistence(timeout:10)); button("journey-aboard").tap()
        }
        waitFor("The trip is under way on return") { self.state()["started"] as? Bool == true }
        if !english {
            XCTAssertTrue(button("car-boarded").waitForExistence(timeout:10))
            capture("taxi-\(name)-waiting")
            button("car-boarded").tap()
        }
        XCTAssertTrue(button("car-left").waitForExistence(timeout:10))
        capture("taxi-\(name)-aboard")
        button("car-show-driver").tap()
        XCTAssertTrue(button("driver-card-close").waitForExistence(timeout:10))
        capture("taxi-\(name)-driver")
        button("driver-card-close").tap()
        // Pressed too soon: one step back, and on again.
        XCTAssertTrue(button("journey-more").waitForExistence(timeout:10)); button("journey-more").tap()
        XCTAssertTrue(button("car-undo").waitForExistence(timeout:5)); button("car-undo").tap()
        XCTAssertTrue(button("car-boarded").waitForExistence(timeout:10)); button("car-boarded").tap()
        XCTAssertTrue(button("car-left").waitForExistence(timeout:10)); button("car-left").tap()
        waitFor("Arrived") { !self.button("car-left").exists && !self.button("journey-call-taxi").exists }
        capture("taxi-\(name)-arrived")
    }
    /// 55688 takes no places from another app: the page says what to tell the operator, and the trip starts once
    /// the rider says that a car is coming.
    func testTaiwanTaxiTellsWhatToSayAndStartsWhenACarIsFound() {
        launch(["--preview-mixed-planning","--preview-taxi","--usability-fixture","--test-journey-selection","--test-taxi-opened"])
        guard requireRouteMenu() else { return }
        XCTAssertTrue(button("journey-taxi").waitForExistence(timeout:10)); firstTap("journey-taxi", leadsTo:"journey-call-taxi")
        button("journey-call-taxi").tap()
        XCTAssertTrue(button("taxi-55688").waitForExistence(timeout:10), "Without Uber, 55688 stands first")
        XCTAssertTrue(button("taxi-uber").exists)
        capture("taxi-55688-choices")
        button("taxi-55688").tap()
        XCTAssertTrue(button("taxi-say-pickup").waitForExistence(timeout:10))
        waitFor("The pickup has an address") { self.button("taxi-say-pickup").label.contains("市府路1號") }
        XCTAssertTrue(button("taxi-phone").isHittable, "The call is on the screen without scrolling")
        capture("taxi-55688-page")
        button("taxi-phone").tap()
        XCTAssertTrue(button("taxi-got-one").waitForExistence(timeout:10))
        XCTAssertEqual(state()["started"] as? Bool, false, "Nobody has said yet that a car is coming")
        capture("taxi-55688-asks")
        button("taxi-not-yet").tap()
        XCTAssertTrue(button("taxi-got-one").waitForNonExistence(timeout:5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(button("taxi-close").waitForExistence(timeout:10)); button("taxi-close").tap()
        // The one taken last is one tap away from now on.
        waitFor("The button names it") { self.button("journey-call-taxi").label.contains("55688") }
        capture("taxi-55688-remembered")
        button("journey-call-taxi").tap()
        XCTAssertTrue(button("taxi-page-close").waitForExistence(timeout:10)); button("taxi-page-close").tap()
        XCTAssertTrue(button("taxi-55688-app").waitForNonExistence(timeout:10), "Closed at once, not by way of the choices")
        button("journey-call-taxi").tap()
        XCTAssertTrue(button("taxi-55688-app").waitForExistence(timeout:10)); button("taxi-55688-app").tap()
        XCTAssertTrue(button("taxi-got-one").waitForExistence(timeout:10)); button("taxi-got-one").tap()
        waitFor("The trip is under way") { self.state()["started"] as? Bool == true }
        XCTAssertTrue(button("car-boarded").waitForExistence(timeout:10))
        capture("taxi-55688-waiting")
    }
    /// A car to the metro is a route like the others: first the car, then the train, never both at once.
    func testACarToTheMetroHandsOverToTheTrain() {
        launch(["--preview-mixed-planning","--preview-taxi","--usability-fixture","--test-journey-selection"])
        guard requireRouteMenu() else { return }
        let ids = (state()["options"] as? [[String:Any]] ?? []).compactMap { $0["id"] as? String }
        let id = ids.first { $0.contains("#taxi-access") } ?? ""
        XCTAssertFalse(id.isEmpty)
        firstTap("journey-all-options", leadsTo:"journey-option-"+(ids.first ?? ""))
        let row = button("journey-option-"+id), list = app.scrollViews.firstMatch
        for _ in 0..<6 where !(row.exists && row.isHittable && row.frame.maxY <= list.frame.maxY - 44) { list.swipeUp() }
        capture("taxi-part-full-list")
        row.tap()
        XCTAssertTrue(button("journey-go-"+id).waitForExistence(timeout:10))
        capture("taxi-part-card")
        button("journey-go-"+id).tap()
        waitFor("The trip is under way") { self.state()["started"] as? Bool == true }
        XCTAssertTrue(button("journey-call-taxi").waitForExistence(timeout:10))
        XCTAssertFalse(button("journey-walk-to-stop").exists)
        XCTAssertFalse(button("journey-board").exists, "In the car, boarding the train is not offered")
        capture("taxi-part-first")
        button("car-boarded").tap()
        XCTAssertTrue(button("car-left").waitForExistence(timeout:10))
        capture("taxi-part-aboard")
        button("car-left").tap()
        XCTAssertTrue(button("journey-board").waitForExistence(timeout:10))
        XCTAssertFalse(button("journey-walk-to-stop").exists); XCTAssertFalse(button("journey-call-taxi").exists)
        capture("taxi-part-platform")
        button("journey-board").tap()
        XCTAssertTrue(button("journey-alight").waitForExistence(timeout:10))
    }
    func testTwoBikeConnectionsHaveSeparateInspectableStations() {
        launch(["--preview-youbike-planning","--preview-youbike-dual","--usability-fixture","--test-journey-selection","--test-map-controls","--test-language","en"])
        guard requireRouteMenu() else { return }
        let id = state()["selected"] as? String ?? ""
        XCTAssertFalse(id.isEmpty)
        var readySince: Date?
        waitFor("Both bike connections fit the completed map") {
            let value = self.camera()
            guard value["cameraMoving"] as? Bool == false, value["fullyRendered"] as? Bool == true,
                  let frame = value["routeFraming"] as? [String:Any], frame["inside"] as? Bool == true else {
                readySince = nil;return false
            }
            if readySince == nil { readySince = Date() }
            return Date().timeIntervalSince(readySince!) >= 1
        }
        capture("mixed-two-bike-connections-compact")
        let record=(state()["options"] as? [[String:Any]])?.first { $0["id"] as? String == id }
        let legs=record?["bike_legs"] as? [Int] ?? []
        let minutes=record?["bike_ride_minutes"] as? [Int] ?? []
        for (position,index) in legs.enumerated() {
            let chain=app.descendants(matching:.any).matching(identifier:"journey-chain-bike-\(index)").firstMatch
            XCTAssertTrue(chain.exists)
            if minutes.indices.contains(position) { XCTAssertEqual(chain.label,"Ride \(minutes[position]) min") }
        }
        XCTAssertTrue(button("journey-steps-"+id).isEnabled)
        firstTap("journey-steps-"+id, leadsTo:"journey-start-navigation")
        XCTAssertTrue(button("journey-bike-pickup-0").exists)
        let options = state()["options"] as? [[String:Any]] ?? []
        let selected = options.first { $0["id"] as? String == id }
        let bikeLegs = selected?["bike_legs"] as? [Int] ?? []
        XCTAssertEqual(bikeLegs.count,2)
        let lastIndex = bikeLegs.last ?? -1
        let dropoff = button("journey-bike-dropoff-\(lastIndex)")
        // A row under the Go button counts as hittable, though the button takes the tap.
        let go = button("journey-start-navigation").frame.minY
        for _ in 0..<6 { if dropoff.isHittable, dropoff.frame.maxY < go { break };app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(dropoff.isHittable);capture("mixed-two-bike-connections-steps");dropoff.tap()
        XCTAssertTrue(button("bike-station-close").waitForExistence(timeout:15))
        XCTAssertTrue(app.staticTexts["bike-station-return-status"].exists)
        button("bike-station-close").tap()
        XCTAssertEqual(state()["selected"] as? String,id)
        XCTAssertEqual(state()["started"] as? Bool,false)
        // Single taps only: retries would hide the paging collection swallowing an action.
        // Repeated round trips also exercise actions after the live time labels redraw.
        for _ in 0..<2 {
            button("journey-back").tap()
            XCTAssertTrue(button("journey-all-options").waitForExistence(timeout:10))
            XCTAssertEqual(state()["selected"] as? String,id)
            XCTAssertTrue(button("journey-steps-"+id).isHittable)
            button("journey-steps-"+id).tap()
            XCTAssertTrue(button("journey-start-navigation").waitForExistence(timeout:10))
            XCTAssertEqual(state()["started"] as? Bool,false)
        }
    }
    /// A trip for later has nothing to start yet. In the same place stands 「提醒我」; the map keeps it in sight until its time.
    func testATripForLaterOffersAReminderThatStaysOnTheMap() {
        launch(["--preview-mixed-planning","--preview-later","--usability-fixture","--test-journey-selection","--test-notifications-allowed"])
        guard requireRouteMenu() else { return }
        let id = state()["selected"] as? String ?? "", remind = button("journey-remind-"+id)
        XCTAssertFalse(id.isEmpty); XCTAssertTrue(remind.waitForExistence(timeout:10))
        XCTAssertFalse(button("journey-go-"+id).exists, "Nothing can start hours ahead")
        capture("later-offers-a-reminder")
        remind.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5)).tap()
        if !remind.wait(for:\.isSelected, toEqual:true, timeout:8) {
            // The first touch of a launch may be taken back by the simulator.
            remind.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5)).tap()
            XCTAssertTrue(remind.wait(for:\.isSelected, toEqual:true, timeout:8))
        }
        capture("later-reminder-set")
        button("journey-steps-"+id).tap()
        XCTAssertTrue(button("journey-remind").waitForExistence(timeout:10)); XCTAssertTrue(button("journey-remind").isSelected, "The steps know of it too")
        XCTAssertFalse(button("journey-start-navigation").exists)
        capture("later-reminder-steps")
        button("journey-back").tap(); XCTAssertTrue(button("journey-close").waitForExistence(timeout:10)); button("journey-close").tap()
        XCTAssertTrue(button("home-destination-search").waitForExistence(timeout:10))
        XCTAssertTrue(button("departure-reminder").waitForExistence(timeout:10)); capture("later-reminder-on-the-map")
        button("departure-reminder-cancel").tap()
        XCTAssertTrue(button("departure-reminder").waitForNonExistence(timeout:10)); capture("later-reminder-cancelled")
    }
    func testUnavailablePickupStillAllowsPreviewButCannotStartNavigation() {
        launch(["--preview-youbike-planning","--preview-youbike-empty","--usability-fixture","--test-journey-selection","--test-language","en"])
        guard requireRouteMenu() else { return }
        let id = state()["selected"] as? String ?? ""
        XCTAssertFalse(id.isEmpty)
        XCTAssertFalse(button("journey-go-"+id).isEnabled)
        let steps = button("journey-steps-"+id)
        XCTAssertTrue(steps.isEnabled,"The rider must be able to inspect and adjust an unavailable pickup")
        firstTap("journey-steps-"+id, leadsTo:"journey-start-navigation")
        XCTAssertFalse(button("journey-start-navigation").isEnabled)
        XCTAssertTrue(button("journey-bike-pickup-0").exists)
        XCTAssertEqual(state()["started"] as? Bool,false)
        capture("mixed-empty-pickup-still-inspectable")
    }
}

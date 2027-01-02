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
        launch(["--test-map-controls", "--test-tap-log", "--test-journey-selection", "--preview-trip", from + ";" + to, "--preview-depart", String(depart)] + extra)
        XCTAssertTrue(app.staticTexts["journey-timing-state"].waitForExistence(timeout: 60))
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let state = self.state()
            return state["planning"] as? Bool == false && state["checking"] as? Bool == false &&
                (!self.options.isEmpty || !(state["message"] as? String ?? "").isEmpty)
        }, object: nil)
        let done = XCTWaiter.wait(for: [settled], timeout: 240) == .completed
        print("RAIL_STATE \(state())")
        XCTAssertTrue(done, "The trip is planned")
        let card = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-preview-duration-")).firstMatch
        XCTAssertTrue(card.isHittable, "The travel time stays inside its card")
        let page = button("journey-option-" + String(card.identifier.dropFirst("journey-preview-duration-".count)))
        if page.exists { XCTAssertGreaterThanOrEqual(card.frame.minY, page.frame.minY - 1, "The travel time is not pushed out at the top") }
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
    /// Asked at eleven at night: the night coach is there first, and the first train of the morning stands beside it.
    func testLateAtNightTheMorningTrainIsOffered() {
        plan("松山,25.0500,121.5700", "高雄文化中心,22.6303,120.3177", depart: 23)
        capture("rail-night-card")
        let morning = options.first { modes($0).contains("train") }?["arrival_label"] as? String ?? ""
        XCTAssertTrue(morning.contains(" 08:") || morning.contains(" 09:"), "\(options)")
        // Which of the two comes first depends on the day: on a Monday the first train is there early enough to lead.
        let train = app.buttons.matching(NSPredicate(format: "(identifier BEGINSWITH %@ OR identifier BEGINSWITH %@) AND label CONTAINS %@", "journey-compare-", "journey-option-", "高鐵")).firstMatch
        XCTAssertTrue(train.exists && train.label.contains("明天") && train.label.contains("出發"), "The morning's train says when it leaves: \(train.exists ? train.label : "none")")
        XCTAssertTrue(options.contains { !modes($0).contains("train") }, "The night coach stands beside it: \(options)")
        openSteps(); capture("rail-night-steps")
        app.terminate()
        plan("松山,25.0500,121.5700", "高雄文化中心,22.6303,120.3177", depart: 23, extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXL"])
        capture("rail-night-card-large")
    }
    /// Within the city before the first metro: a taxi now, and beside it a trip of the morning, not a night bus and
    /// hours at a stop.
    func testBeforeTheFirstMetroNobodyWaitsOutside() {
        plan("台北車站,25.0478,121.5170", "內湖站,25.0837,121.5944", depart: 1, extra: ["--test-uber-installed"])
        capture("city-night-card")
        XCTAssertEqual(options.first?["label"] as? String, "計程車", "Nothing else runs for hours: \(options.first ?? [:])")
        let first = options.first { $0["label"] as? String != "計程車" } ?? [:]
        XCTAssertEqual(first["stranded"] as? Double ?? -1, 0, "\(first)")
        XCTAssertLessThan(first["trip"] as? Double ?? .infinity, 2 * 3_600, "\(first)")
        XCTAssertEqual(first["unknown"] as? Int ?? -1, 0, "The first bus or metro of the morning has a time: \(first)")
        XCTAssertTrue(app.staticTexts["journey-morning-note"].exists, "It says that these are trips of the morning")
        XCTAssertLessThan(button("journey-all-options").frame.maxY, app.frame.maxY - 8, "Its line does not push the last button off the panel")
        // A ride for one in the morning is not called at the time it is planned.
        button("journey-call-taxi").tap()
        XCTAssertTrue(button("taxi-uber").waitForExistence(timeout: 10), "The choices, not Uber itself")
        XCTAssertTrue(button("taxi-uber").label.contains("預約"), button("taxi-uber").label)
        capture("city-night-taxi")
        button("taxi-close").tap()
        XCTAssertEqual(state()["started"] as? Bool, false)
        button("journey-compare-" + (first["id"] as? String ?? "")).tap()
        openSteps(); capture("city-night-steps")
        XCTAssertFalse(app.staticTexts["末班已過"].exists, "Tonight's last bus says nothing about the morning")
    }
    /// More rides than one line has room for: the train keeps its name, the others are counted.
    func testMoreRidesThanFitAreCounted() {
        plan("松山,25.0500,121.5700", "高雄文化中心,22.6303,120.3177", extra: ["--test-narrow-chain"])
        capture("rail-many-rides-card")
        let card = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-option-")).firstMatch
        XCTAssertTrue(card.label.contains("高鐵"), card.label)
        XCTAssertTrue(card.label.contains("段接駁"), card.label)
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
    /// Asked for from the same menu as cycling and walking, the taxi leads the list with its time and its fare.
    func testATaxiAskedForStandsFirst() {
        plan("台中高鐵站,24.1122,120.6158", "台中市政府,24.1618,120.6469")
        XCTAssertNotEqual(options.first?["id"] as? String, "taxi")
        let choice = app.buttons["計程車優先"]
        XCTAssertTrue(tapMiddle("assistant-trip-adjust", shows: choice), app.staticTexts["touch-log"].label)
        capture("taxi-mode-menu"); choice.tap()
        let first = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let state = self.state()
            return state["planning"] as? Bool == false && state["checking"] as? Bool == false && self.options.first?["id"] as? String == "taxi"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [first], timeout: 240), .completed, "\(options)")
        XCTAssertTrue(button("journey-call-taxi").waitForExistence(timeout: 10), "It can be called from the card")
        XCTAssertTrue(options.contains { self.modes($0).contains("metro") }, "The others stay in the list")
        capture("taxi-mode-card")
        app.terminate()
        // A bus once an hour or less against half an hour on foot: the walk is there to choose.
        plan("謝厝,23.9928,120.6346", "芬園電信局,24.0080,120.6275", depart: 10)
        XCTAssertTrue(options.contains { $0["id"] as? String == "walking" }, "\(options)")
        capture("walk-beside-rare-buses")
        app.terminate()
        // Across the river it is eight kilometres by road: nobody is told to walk that. The village lies off every mapped path,
        // so the trip by bus ends at the road and says the rest in words.
        plan("山上加油站,23.1066,120.3500", "大內口,23.1165,120.3790", depart: 10)
        XCTAssertFalse(options.contains { $0["id"] as? String == "walking" }, "\(options)")
        let bus = options.first { self.modes($0).contains("bus") }?["id"] as? String ?? ""
        XCTAssertFalse(bus.isEmpty, "\(options)")
        XCTAssertFalse(app.staticTexts["journey-morning-note"].exists, "A long wait in the daytime is no night")
        if !button("journey-steps-"+bus).exists { XCTAssertTrue(tapMiddle("journey-compare-"+bus, leadsTo: "journey-steps-"+bus), app.staticTexts["touch-log"].label) }
        capture("rare-bus-by-day"); button("journey-steps-"+bus).tap()
        XCTAssertTrue(button("journey-back").waitForExistence(timeout: 10)); capture("walk-off-the-path-steps")
    }
    /// Over the harbour to Cijin by the city's boat.
    func testTheFerryToCijin() {
        plan("美麗島站,22.6314,120.3020", "旗津老街,22.6135,120.2680", depart: 10)
        capture("ferry-card")
        XCTAssertTrue(options.contains { self.modes($0).contains("ferry") }, "\(options)")
        openSteps(); capture("ferry-steps")
    }
    /// Along Taichung's boulevard a dozen routes go the same way: the others are named, and one tap takes one of them.
    func testTheOtherBusesOfTheSameWay() {
        plan("東海大學,24.1815,120.6040", "台中車站,24.1371,120.6850", depart: 14)
        capture("companions-card"); openSteps()
        let row = app.descendants(matching: .any)["companion-buses"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "The other routes along the boulevard are named")
        capture("companions-steps")
        let other = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "companion-bus-")).firstMatch
        let name = other.identifier.replacingOccurrences(of: "companion-bus-", with: "")
        let before = options.first?["total"] as? Double ?? 0
        other.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "搭乘 \(name) 公車")).firstMatch.waitForExistence(timeout: 10), "The trip is now by " + name)
        XCTAssertFalse(app.buttons["companion-bus-" + name].exists)
        XCTAssertLessThan(options.first?["total"] as? Double ?? .infinity, before + 720, "The first named is one the rider can catch")
        capture("companions-switched")
    }
    /// Taichung's buses report nothing the app can read without paying, so they are planned by their timetable.
    func testTaichungBusesByTheTimetable() {
        plan("東海大學,24.1815,120.6040", "台中車站,24.1371,120.6850", depart: 14)
        capture("taichung-bus-card")
        XCTAssertTrue(options.contains { self.modes($0).contains("bus") }, "\(options)")
        XCTAssertEqual(options.first?["unknown"] as? Int ?? -1, 0, "Its waits are known: \(options.first ?? [:])")
        button("journey-all-options").tap()
        XCTAssertTrue(app.navigationBars["路線"].waitForExistence(timeout: 10))
        capture("taichung-bus-options")
        firstOption.tap(); openSteps(); capture("taichung-bus-steps")
        app.terminate()
        launch(["--test-map-controls", "--preview-station", "TXG-341"])
        let expand = app.buttons["map-station-expand"]
        XCTAssertTrue(expand.waitForExistence(timeout: 120), "The city is read and its stop chosen"); sleep(4)
        capture("taichung-stop-map")
        expand.tap()
        if !app.buttons["map-station-details"].waitForExistence(timeout: 5) { print("TOUCH_LOST map-station-expand"); expand.tap() }
        if app.buttons["map-station-details"].waitForExistence(timeout: 5) { app.buttons["map-station-details"].tap() }
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "station-route-TXG")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "The stop lists its buses")
        capture("taichung-stop-board")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["route-departures"].firstMatch.waitForExistence(timeout: 20), "The route shows when it leaves")
        capture("taichung-route")
    }
    /// Where a county numbers every variant of a bus, its stops still name the bus, and one tap opens it. What is live
    /// counts down; what is not stays with the timetable and says so.
    func testABoardInTainanNamesItsBusesAndTellsLiveFromPlanned() {
        launch(["--test-map-controls", "--preview-station", "TNN-1094", "--preview-city-live"])
        let expand = app.buttons["map-station-expand"]
        XCTAssertTrue(expand.waitForExistence(timeout: 120), "The city is read and its stop chosen"); sleep(4)
        capture("tainan-stop-map"); expand.tap()
        if !app.buttons["map-station-details"].waitForExistence(timeout: 5) { print("TOUCH_LOST map-station-expand"); expand.tap() }
        if app.buttons["map-station-details"].waitForExistence(timeout: 5) { app.buttons["map-station-details"].tap() }
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "station-route-TNN")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "The stop lists its buses")
        capture("tainan-stop-board")
        XCTAssertFalse(row.label.contains("TNN"), "A bus is called by its name: " + row.label)
        XCTAssertTrue(app.staticTexts["官方到站預估"].exists, "Some of it is live")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["route-boarding-selector"].firstMatch.waitForExistence(timeout: 20), "The bus opens")
        capture("tainan-route")
    }
    /// How late TRA's trains run, on the station's board and in the steps of a trip.
    func testLateTrainsSayHowLate() {
        launch(["--test-map-controls", "--preview-station", "rail:TRA:1000", "--preview-city-live"])
        let late = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "晚 ")).firstMatch
        let expand = app.buttons["map-station-expand"]
        if expand.waitForExistence(timeout: 60) { sleep(3); expand.tap() }
        if app.buttons["map-station-details"].waitForExistence(timeout: 5) { app.buttons["map-station-details"].tap() }
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "rail-departure-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 60), "The station lists its trains"); sleep(12)
        capture("tra-board-delays")
        let board = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@ AND (label CONTAINS %@ OR label CONTAINS %@)", "rail-departure-", "晚", "準點"))
        XCTAssertTrue(late.exists || board.firstMatch.exists, row.label)
    }
    /// The airport line and its two kinds of train, the light rail, the gondola and Taoyuan's timetabled buses.
    func testTheAirportLineLightRailsAndTaoyuan() {
        plan("台北車站,25.0478,121.5170", "桃園機場第一航廈,25.0806,121.2386", depart: 10)
        capture("north-airport-card")
        XCTAssertTrue(options.contains { Set(self.modes($0)) == ["metro"] }, "\(options)")
        openSteps(); capture("north-airport-steps")
        app.terminate()
        plan("大溪老街,24.8846,121.2880", "台北車站,25.0478,121.5170", depart: 10)
        capture("north-daxi-card")
        XCTAssertTrue(modes(options.first ?? [:]).contains("bus"), "\(options)")
        XCTAssertEqual(options.first?["unknown"] as? Int ?? -1, 0, "Its waits are known: \(options.first ?? [:])")
        openSteps(); capture("north-daxi-steps")
        app.terminate()
        for (id, name) in [("metro:TYMC:A1", "airport"), ("TAO-4288", "daxi")] {
            launch(["--test-map-controls", "--preview-station", id])
            let expand = app.buttons["map-station-expand"]
            XCTAssertTrue(expand.waitForExistence(timeout: 120), id); sleep(4)
            capture("north-stop-map-" + name)
            expand.tap()
            if !app.buttons["map-station-details"].waitForExistence(timeout: 5) { print("TOUCH_LOST map-station-expand"); expand.tap() }
            if app.buttons["map-station-details"].waitForExistence(timeout: 5) { app.buttons["map-station-details"].tap() }
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "station-route-")).firstMatch.waitForExistence(timeout: 30), id)
            capture("north-stop-board-" + name)
            app.terminate()
        }
        for (name, view) in [("airport-line", "25.045,121.33,10.6,0,0"), ("sanchong-3d", "25.0555,121.4840,15.2,55,250"), ("linkou-3d", "25.0660,121.3610,14.6,50,300"), ("danhai", "25.1900,121.4330,13.4,0,0"),
                             ("ankeng", "24.9560,121.5000,13.2,0,0"), ("gondola", "24.9780,121.5880,13.2,0,0")] {
            launch(["--test-map-controls", "--preview-camera", view, "--preview-train-hour", "9"])
            XCTAssertTrue(app.staticTexts["map-camera-state"].waitForExistence(timeout: 60)); sleep(20)
            capture("north-map-" + name)
            app.terminate()
        }
    }
    /// Every county's buses by their timetable, and the coaches between cities beside the trains.
    func testCoachesAndTheOtherCounties() {
        plan("台北車站,25.0478,121.5170", "羅東夜市,24.6766,121.7697", depart: 10)
        capture("island-luodong-card")
        XCTAssertTrue(options.contains { self.modes($0).contains("bus") && !self.modes($0).contains("train") }, "A coach goes there too: \(options)")
        XCTAssertTrue(options.allSatisfy { $0["unknown"] as? Int == 0 }, "\(options)")
        button("journey-all-options").tap()
        XCTAssertTrue(app.navigationBars["路線"].waitForExistence(timeout: 10)); capture("island-luodong-options")
        app.terminate()
        for (name, from, to) in [("hualien", "花蓮車站,23.9930,121.6011", "七星潭,24.0294,121.6297"),
                                 ("kaohsiung", "高雄車站,22.6394,120.3020", "佛光山,22.7500,120.4440"),
                                 ("kenting", "台北車站,25.0478,121.5170", "墾丁大街,21.9450,120.7980")] {
            plan(from, to, depart: 10)
            capture("island-" + name + "-card")
            XCTAssertTrue(options.contains { self.modes($0).contains("bus") }, "\(name): \(options)")
            openSteps(); capture("island-" + name + "-steps")
            app.terminate()
        }
    }
    func testStationBoardsAndTheRailwayOnTheMap() {
        launch(["--test-map-controls", "--preview-station", "rail:THSR:1040"])
        // The station is chosen after the first live poll, which takes up to a minute on a busy machine.
        let expand = app.buttons["map-station-expand"]
        XCTAssertTrue(expand.waitForExistence(timeout: 120)); sleep(4)
        capture("rail-map-taichung")
        expand.tap()
        // The simulator drops a first touch now and then (tap-reliability counts those); the board is what this checks.
        if !app.buttons["map-station-details"].waitForExistence(timeout: 5) { print("TOUCH_LOST map-station-expand"); expand.tap() }
        if app.buttons["map-station-details"].waitForExistence(timeout: 5) { app.buttons["map-station-details"].tap() }
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "rail-departure-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 40), "The station lists its next trains")
        capture("rail-station-board")
        app.terminate()
        for (name, view) in [("taiwan", "23.75,120.95,6.9"), ("kaohsiung-metro", "22.655,120.32,11.2"), ("taichung-metro", "24.15,120.655,11.6"),
                             // Close up and tilted: viaducts, buildings and hills stand in 3D here as they do in Taipei.
                             ("taichung-hsr-3d", "24.1121,120.6158,15.6,55,25"), ("taichung-street-3d", "24.1618,120.6469,15.8,55,340"),
                             ("kaohsiung-3d", "22.7290,120.3230,15.4,55,20"), ("central-range", "23.9,121.1,8.6")] {
            launch(["--test-map-controls", "--preview-camera", view, "--preview-train-hour", "9"])
            let zoom = Double(view.split(separator: ",")[2])!
            let placed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let data = self.app.staticTexts["map-camera-state"].label.data(using: .utf8),
                      let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
                return abs((value["zoom"] as? Double ?? 0) - zoom) < 0.3 && (value["metroLines"] as? Int ?? 0) >= 16
            }, object: nil)
            XCTAssertTrue(app.staticTexts["map-camera-state"].waitForExistence(timeout: 60))
            XCTAssertEqual(XCTWaiter.wait(for: [placed], timeout: 60), .completed, "The map shows " + name)
            sleep(10); capture("rail-map-" + name)
            app.terminate()
        }
    }
    /// The railways, 高雄 and 台中 run by their published times: the trains move, open a card and can be followed.
    /// The cars of every system as the map draws them, from the front and from behind.
    func testEverySystemHasItsOwnTrain() {
        for (name, view) in [("front", "25.06945,121.5525,18.4,55,20"), ("metros", "25.06942,121.55228,19.4,58,30"), ("railways", "25.06942,121.55268,19.4,58,30"), ("above", "25.0697,121.5525,18.0,30,0"), ("doors", "25.06955,121.55204,19.7,62,70")] {
            launch(["--test-map-controls", "--preview-camera", view, "--preview-train-gallery"] + (name == "doors" ? ["--preview-train-doors"] : []))
            XCTAssertTrue(app.staticTexts["map-camera-state"].waitForExistence(timeout: 60)); sleep(name == "front" ? 25 : 12)
            capture("train-gallery-" + name)
            app.terminate()
        }
    }
    func testTrainsMoveByTheTimetable() {
        func map() -> [String: Any] {
            guard let data = app.staticTexts["map-camera-state"].label.data(using: .utf8) else { return [:] }
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
        for (name, view, railways) in [("kaohsiung", "22.6480,120.3030,13.2", false), ("taichung", "24.1370,120.6860,12.4", true)] {
            launch(["--test-map-controls", "--preview-camera", view, "--preview-train-hour", "9"])
            XCTAssertTrue(app.staticTexts["map-camera-state"].waitForExistence(timeout: 60))
            let there = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let state = map()
                return abs((state["zoom"] as? Double ?? 0) - Double(view.split(separator: ",")[2])!) < 0.3 &&
                    state["trainHitID"] != nil && (state["scheduledRail"] as? Int ?? 0) > 80
            }, object: nil)
            let shown = XCTWaiter.wait(for: [there], timeout: 90) == .completed
            print("TRAIN_STATE \(name) \(map().filter { $0.key.lowercased().contains("train") })")
            XCTAssertTrue(shown, "Trains run in " + name)
            XCTAssertGreaterThan(map()["scheduledTrains"] as? Int ?? 0, map()["scheduledRail"] as? Int ?? 0, "The metros run too")
            capture("rail-trains-" + name)
            // The nearest one moves within a stop's length of time.
            let first = map(), id = first["trainHitID"] as? String ?? "", start = Date()
            var moved = false
            while !moved, Date().timeIntervalSince(start) < 75 {
                sleep(5); let state = map()
                moved = state["trainHitID"] as? String != id ||
                    hypot((state["trainHitX"] as? Double ?? 0) - (first["trainHitX"] as? Double ?? 0), (state["trainHitY"] as? Double ?? 0) - (first["trainHitY"] as? Double ?? 0)) > 2
            }
            XCTAssertTrue(moved, "The train moves")
            let label = app.descendants(matching: .any)["map-scheduled-train-label"].firstMatch
            for _ in 0..<4 where !label.exists {
                let state = map()
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: state["trainHitX"] as? Double ?? 0, dy: state["trainHitY"] as? Double ?? 0)).tap()
                _ = label.waitForExistence(timeout: 6)
            }
            XCTAssertTrue(label.exists, "A tapped train says which one it is")
            capture("rail-train-card-" + name)
            let hides = map()["labelHides"] as? Int
            XCTAssertNotNil(hides)
            app.buttons["map-scheduled-train-follow"].firstMatch.tap(); sleep(8)
            XCTAssertEqual(map()["followingTrain"] as? Bool, true)
            XCTAssertEqual(map()["labelHides"] as? Int, hides, "The card stays in place while its train is followed")
            capture("rail-train-follow-" + name)
            app.terminate()
        }
    }
    /// The airport line says where its trains are: the card tells how late one runs and how full its cars are.
    func testAnAirportTrainTellsItsDelayAndItsRoom() {
        func map() -> [String: Any] {
            guard let data = app.staticTexts["map-camera-state"].label.data(using: .utf8) else { return [:] }
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
        launch(["--test-map-controls", "--preview-camera", "25.0930,121.2650,12.0", "--preview-train-hour", "9", "--preview-airport-live"])
        XCTAssertTrue(app.staticTexts["map-camera-state"].waitForExistence(timeout: 60))
        let live = app.descendants(matching: .any)["map-train-live"].firstMatch, began = Date()
        // The nearest train may be a train of another line: another one is tried until one of the airport's is found.
        while !live.exists, Date().timeIntervalSince(began) < 150 {
            let state = map()
            guard let id = state["trainHitID"] as? String, id.contains("TYMC"), let x = state["trainHitX"] as? Double, let y = state["trainHitY"] as? Double else { sleep(3); continue }
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).tap()
            _ = live.waitForExistence(timeout: 30)
        }
        XCTAssertTrue(live.exists, "\(map().filter { $0.key.lowercased().contains("train") })")
        XCTAssertTrue(app.descendants(matching: .any)["train-crowding"].firstMatch.exists)
        capture("rail-airport-live")
    }
    private func openSteps() {
        let steps = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "journey-steps-")).firstMatch
        XCTAssertTrue(steps.waitForExistence(timeout: 15))
        XCTAssertTrue(tapMiddle(steps.identifier, shows: app.staticTexts["journey-destination-title"]), app.staticTexts["touch-log"].label)
    }
}

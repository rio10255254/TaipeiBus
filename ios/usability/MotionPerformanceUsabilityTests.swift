import XCTest

/// What the interface's never-ending decoration costs on the system and iPhone this runs on, and
/// the trip interactions walked through there. Each piece is measured alone in the motion lab,
/// moving and held still, for main-thread CPU and frame pacing. Simulator figures compare a piece
/// with its own still state and with the others; they are not a phone's absolute numbers.
final class MotionPerformanceUsabilityTests: JourneyUsabilityTestBase {
    private func report() -> [String: Any] {
        let text = app.staticTexts["motion-cost-state"].label
        guard let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return value
    }
    /// Windows that began after `since`, so neither the launch nor a query of the screen is in them.
    private func quiet(_ report: [String: Any], since: TimeInterval) -> [[String: Any]] {
        (report["windows"] as? [[String: Any]] ?? []).filter { (($0["began"] as? NSNumber)?.doubleValue ?? 0) >= since }
    }
    private func summary(_ windows: [[String: Any]]) -> [String: Any] {
        func values(_ key: String) -> [Double] { windows.compactMap { ($0[key] as? NSNumber)?.doubleValue }.sorted() }
        func median(_ key: String) -> Double { let all = values(key); return all.isEmpty ? -1 : all[all.count / 2] }
        // Typed, so `last` is the property and not the `last(where:)` method boxed as Any.
        let longest: Double = values("longest_ms").last ?? -1
        return ["main_cpu_pct": median("main_cpu_pct"), "process_cpu_pct": median("process_cpu_pct"), "fps": median("fps"),
                "map_fps": median("map_fps"), "map_rate": median("map_rate"),
                "map_rate_busy_windows": Int(values("map_rate_busy").reduce(0, +)),
                "delayed_frames": Int(values("delayed").reduce(0, +)), "longest_ms": longest,
                "windows": windows.count]
    }
    /// One launch of the lab: wait until it shows, then leave it alone for `seconds` before one read.
    /// Once in a while the simulator's screen stops ticking after a few seconds, with the app idle at 0 % CPU: nothing was
    /// measured then, and a second launch is. A second one without figures fails.
    private func measure(_ component: String, still: Bool, seconds: Double = 27, again: Bool = true) -> (summary: [String: Any], report: [String: Any]) {
        launch(["--test-motion-lab", component] + (still ? ["--test-still-decor"] : []))
        XCTAssertTrue(app.staticTexts["motion-cost-state"].waitForExistence(timeout: 60))
        let since = Date().timeIntervalSince1970 + 0.5
        Thread.sleep(forTimeInterval: seconds)
        let value = report()
        if !still { capture("motion-lab-" + component) }
        app.terminate()
        let windows = quiet(value, since: since)
        if windows.count < 3, again {
            print("MOTION-COST-AGAIN \(component) still=\(still) windows=\(windows.count)")
            return measure(component, still: still, seconds: seconds, again: false)
        }
        XCTAssertGreaterThanOrEqual(windows.count, 3, "\(component): too few quiet windows in \(value)")
        return (summary(windows), value)
    }
    private func publish(_ name: String, _ value: [String: Any]) {
        // JSONSerialization raises (not throws) on a value it cannot write; check first.
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
            XCTFail("Not JSON: \(value)"); return
        }
        let text = String(decoding: data, as: UTF8.self)
        print("MOTION-COST-RESULT " + name + " " + text)
        let attachment = XCTAttachment(string: text)
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testDecorationLeavesTheMainThreadFree() {
        var rows: [[String: Any]] = []
        var device: [String: Any] = [:]
        for component in ["idle", "pulse", "symbols", "loading", "orb", "orb-large", "glow", "preview"] {
            let moving = measure(component, still: false)
            let still = measure(component, still: true)
            if device.isEmpty {
                device = ["os": moving.report["os"] as? String ?? "", "device": moving.report["device"] as? String ?? "",
                          "model": moving.report["model"] as? String ?? "", "screen_hz": moving.report["screen_hz"] as? Int ?? 0]
            }
            XCTAssertEqual(still.report["still"] as? Bool, true)
            XCTAssertEqual(moving.report["still"] as? Bool, false)
            let extra = ((moving.summary["main_cpu_pct"] as? Double) ?? 0) - ((still.summary["main_cpu_pct"] as? Double) ?? 0)
            let row: [String: Any] = ["component": component, "moving": moving.summary, "still": still.summary,
                                      "main_cpu_extra_pct": (extra * 100).rounded() / 100]
            // Each piece is reported as soon as it is measured, so a later failure keeps it.
            publish("motion-cost-" + component, ["device": device, "result": row])
            rows.append(row)
        }
        publish("motion-cost", ["device": device, "results": rows])
        // Pieces animated by Core Animation run in the render server: moving costs the app's main
        // thread no more than holding still does, within measurement noise.
        for row in rows where ["pulse", "symbols", "orb", "orb-large", "glow", "preview"].contains(row["component"] as? String) {
            XCTAssertLessThanOrEqual(row["main_cpu_extra_pct"] as? Double ?? 99, 1.5, "\(row)")
            // Held still, nothing goes on in the background: an effect that ignores the rest cost 5% in both
            // runs, and only the noise of the difference ever showed it.
            XCTAssertLessThanOrEqual((row["still"] as? [String: Any])?["main_cpu_pct"] as? Double ?? 99, 4, "\(row)")
        }
    }

    /// The home map left alone with 2,500 buses moving across the city (the stress fixture): how
    /// often the map is drawn and what the app's threads cost while nobody touches the screen.
    /// This is most of the time the app is open, and where its heat and battery go.
    func testMapAtRestOnThisSystem() {
        launch(["--city-fleet-fixture", "--usability-fixture", "--test-motion-cost"])
        XCTAssertTrue(app.staticTexts["motion-cost-state"].waitForExistence(timeout: 60))
        // The fixture's first positions and the map's first tiles settle first.
        Thread.sleep(forTimeInterval: 12)
        let since = Date().timeIntervalSince1970
        Thread.sleep(forTimeInterval: 31)
        let value = report()
        capture("map-rest")
        let windows = quiet(value, since: since)
        XCTAssertGreaterThanOrEqual(windows.count, 4, "too few quiet windows in \(value)")
        publish("map-rest", ["device": ["os": value["os"] as? String ?? "", "model": value["model"] as? String ?? "",
                                        "screen_hz": value["screen_hz"] as? Int ?? 0],
                             "result": summary(windows)])
    }

    /// The trip with the new feedback, walked through on this system and screen size: pages,
    /// tracking, the itinerary, boarding, the stops sheet, alighting, arriving and a favourite.
    func testTripInteractionsOnThisSystem() {
        // A fixed midday plan and no live poll: route 307 has no service after midnight in Taipei,
        // and the trip must be the same at any hour the workflow runs.
        launch(["--preview-boarding-fixture", "--usability-fixture", "--test-ai-ui", "--test-motion-cost"])
        let board = button("journey-board")
        XCTAssertTrue(board.waitForExistence(timeout: 90))
        capture("motion-trip-waiting")
        let bus = button("boarding-vehicle-TEST-02")
        if bus.exists {
            // Tracking itself is held to its states by JourneyUsabilityTests; here it only has to animate.
            bus.tap(); capture("motion-trip-tracking")
        }
        button("journey-options").tap()
        XCTAssertTrue(button("返回地圖").waitForExistence(timeout: 10))
        capture("motion-trip-itinerary-waiting")
        button("返回地圖").tap()
        XCTAssertTrue(board.waitForExistence(timeout: 10))
        board.tap()
        XCTAssertTrue(button("journey-alight").waitForExistence(timeout: 10))
        capture("motion-trip-on-board")
        button("journey-ride-stops").tap()
        XCTAssertTrue(button("journey-stops-done").waitForExistence(timeout: 10))
        capture("motion-trip-ride-stops")
        button("journey-stops-done").tap()
        XCTAssertTrue(button("journey-alight").waitForExistence(timeout: 10))
        button("journey-options").tap()
        XCTAssertTrue(button("返回地圖").waitForExistence(timeout: 10))
        capture("motion-trip-itinerary-riding")
        button("返回地圖").tap()
        chooseInTripMenu("返回等車")
        XCTAssertTrue(board.waitForExistence(timeout: 10))
        board.tap()
        XCTAssertTrue(button("journey-alight").waitForExistence(timeout: 10))
        button("journey-alight").tap()
        XCTAssertTrue(button("journey-arrive").waitForExistence(timeout: 10))
        capture("motion-trip-last-walk")
        button("journey-arrive").tap()
        XCTAssertTrue(button("完成").waitForExistence(timeout: 10))
        capture("motion-trip-arrived")
        button("完成").tap()
        XCTAssertTrue(button("搜尋目的地").waitForExistence(timeout: 10))
        capture("motion-trip-home")
        let trip = report()
        publish("motion-trip-pacing", ["os": trip["os"] as? String ?? "", "device": trip["device"] as? String ?? "",
                                       "pacing": summary(trip["windows"] as? [[String: Any]] ?? [])])
        XCTAssertEqual(app.state, .runningForeground)
    }
}

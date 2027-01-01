import XCTest

final class AIUITests: XCTestCase {
    /// Screens kept for the spacing review of each build.
    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Tour " + name; shot.lifetime = .keepAlways; add(shot)
    }
    func testSimulatorCameraFallbackReturnsToManualPlateSelection() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.example.TaipeiBus")
        app.launchArguments = ["-AppleLanguages", "(zh-Hant)", "-AppleLocale", "zh_TW", "--test-language", "zh-Hant",
            "--preview-boarding-fixture", "--usability-fixture", "--test-ai-ui"]
        app.launch()
        XCTAssertTrue(app.buttons["journey-board"].waitForExistence(timeout: 90))
        app.buttons["journey-board"].tap()
        XCTAssertTrue(app.buttons["journey-onboard-vehicle"].waitForExistence(timeout: 10))
        app.buttons["journey-onboard-vehicle"].tap()
        XCTAssertTrue(app.buttons["boarding-scan-plate"].waitForExistence(timeout: 10))
        app.buttons["boarding-scan-plate"].tap()
        XCTAssertTrue(app.buttons["plate-manual-fallback"].waitForExistence(timeout: 10))
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Camera unavailable fallback"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["plate-manual-fallback"].tap()
        XCTAssertTrue(app.buttons["onboard-choose-TEST-03"].waitForExistence(timeout: 10))
        app.buttons["onboard-choose-TEST-03"].tap()
        XCTAssertTrue(app.buttons["journey-onboard-vehicle"].label.contains("TEST-03"))
    }
    private func search(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.example.TaipeiBus")
        app.launchArguments = ["-AppleLanguages", "(zh-Hant)", "-AppleLocale", "zh_TW", "--test-language", "zh-Hant",
            "--usability-fixture", "--test-ai-ui"] + extra
        app.launch()
        XCTAssertTrue(app.buttons["home-destination-search"].waitForExistence(timeout: 60))
        app.buttons["home-destination-search"].tap()
        XCTAssertTrue(app.textFields["journey-search-field"].waitForExistence(timeout: 60))
        return app
    }
    private func type(_ text: String, in app: XCUIApplication) {
        let field = app.textFields["journey-search-field"]
        field.tap(); field.typeText(text)
    }
    /// 「回家」, typed and answered: the trip's own card, with the sentence on it.
    private func planASentence(_ extra: [String] = []) -> XCUIApplication {
        let app = search(["--test-ai-review"] + extra)
        type("回家\n", in: app)
        XCTAssertTrue(app.buttons["ai-choice-0"].waitForExistence(timeout: 15))
        app.buttons["ai-choice-0"].tap()
        XCTAssertTrue(app.buttons["assistant-trip-menu"].waitForExistence(timeout: 30), "The trip keeps the sentence it came from")
        return app
    }
    private func sayItAgain(in app: XCUIApplication) {
        app.buttons["assistant-trip-menu"].tap()
        XCTAssertTrue(app.buttons["assistant-trip-again"].waitForExistence(timeout: 5))
        app.buttons["assistant-trip-again"].tap()
    }
    func testChineseNeedsNoServerForOneSentence() {
        continueAfterFailure = false
        // The rules on the phone read Chinese, so the sentence row and the microphone are there without any server.
        let app = search([])
        XCTAssertTrue(app.buttons["journey-search-voice"].exists, "One tap to speak from the search box")
        keep("Search box without a server")
        type("騎單車去台大", in: app)
        XCTAssertTrue(app.buttons["journey-understand-sentence"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["journey-search-typed"].exists, "It can still be searched as a place")
    }
    func testWhereNothingReadsSentencesTheBoxOnlySearches() {
        continueAfterFailure = false
        // English before online understanding is agreed to: no entry that would lead nowhere.
        let app = search(["--test-ai-unavailable"])
        XCTAssertFalse(app.buttons["journey-search-voice"].exists)
        type("騎單車去台大", in: app)
        XCTAssertTrue(app.buttons["journey-search-typed"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["journey-understand-sentence"].exists)
    }
    func testChoiceThenPlansRightAway() {
        continueAfterFailure = false
        let app = search(["--test-ai-review"])
        type("回家", in: app)
        XCTAssertTrue(app.buttons["journey-understand-sentence"].waitForExistence(timeout: 5))
        keep("3 typed sentence")
        app.buttons["journey-understand-sentence"].tap()
        XCTAssertTrue(app.buttons["ai-choice-0"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["ai-choice-2"].exists)
        XCTAssertFalse(app.buttons["ai-choice-3"].exists)
        keep("4 question")
        let question = app.buttons["ai-choice-0"]
        question.tap()
        // Once the choice resolves the trip, planning starts without another confirmation screen.
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: question)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 15), .completed)
    }
    func testSentenceInTheOrdinarySearchBoxIsUnderstood() {
        // Return on a sentence starts understanding without another tap.
        continueAfterFailure = false
        _ = planASentence()
        keep("5 routes")
    }
    func testSettingsOpenWithoutAServer() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.example.TaipeiBus")
        app.launchArguments = ["-AppleLanguages", "(zh-Hant)", "-AppleLocale", "zh_TW", "--test-language", "zh-Hant",
            "--usability-fixture", "--test-ai-ui"]
        app.launch()
        let settings = app.buttons["資料來源與地圖設定"]
        XCTAssertTrue(settings.waitForExistence(timeout: 60)); settings.tap()
        XCTAssertTrue(app.buttons["settings-pro"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["settings-assistant"].exists, "No server in this build: nothing to set")
        XCTAssertFalse(app.buttons["home-voice"].exists)
        keep("6 settings")
    }
    func testSayingItAgainAsksInItsOwnWordsThenTypingTakesOver() {
        continueAfterFailure = false
        let app = planASentence()
        sayItAgain(in: app)
        // A fresh simulator has never been asked: the app explains first, before any system prompt.
        XCTAssertTrue(app.buttons["voice-allow"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["voice-close"].exists)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "The voice screen replaces the keyboard")
        keep("Edge glow asks for the microphone")
        app.buttons["voice-type"].tap()
        // The route panel opens with the typing sheet (a text field or a text view).
        let input = app.descendants(matching: .any).matching(identifier: "ai-request").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["voice-allow"].exists)
    }
    func testFullScreenVoiceStyleOpensAndCloses() {
        continueAfterFailure = false
        // Settings › 語音助理樣式 › 全螢幕; the test above covers the default edge glow.
        let app = planASentence(["-voiceStyle.v1", "fullScreen"])
        sayItAgain(in: app)
        let close = app.buttons["voice-close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertFalse(app.keyboards.firstMatch.exists, "The voice screen replaces the keyboard")
        keep("Full-screen voice style")
        close.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: close)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["assistant-trip-menu"].exists, "Closing returns to the planned trip")
    }
}

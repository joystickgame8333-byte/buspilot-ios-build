import XCTest

final class BusPilotUITests: XCTestCase {
    func testPassiveGPSIsSeparateFromSimulationAndLiveNavigation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-test-passive-screen"]
        app.launch()
        let search = app.buttons["open-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 20))
        search.tap()
        let query = app.textFields["route-query"]
        XCTAssertTrue(query.waitForExistence(timeout: 10))
        query.tap()
        query.typeText("381")
        app.buttons["show-route-28085"].tap()
        app.buttons["start-options"].tap()
        XCTAssertTrue(app.staticTexts["live-blocked"].waitForExistence(timeout: 10))
        app.buttons["start-field-observation"].tap()
        XCTAssertTrue(app.staticTexts["field-mode-status"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["maneuver-text"].exists)
        XCTAssertFalse(app.staticTexts["simulation-status"].exists)
        app.terminate()
        app.launch()
        let resume = app.buttons["resume-trip"]
        XCTAssertTrue(resume.waitForExistence(timeout: 12))
        resume.tap()
        XCTAssertTrue(app.staticTexts["field-mode-status"].waitForExistence(timeout: 10))
        app.buttons["finish-field-observation"].tap()
        XCTAssertTrue(app.buttons["start-options"].waitForExistence(timeout: 10))
    }

    func testFixedRouteLabShowsNativeCameraAndVerifiedGeometryCues() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-test-fixed-route", "-reset-wzdf-persistence"]
        app.launch()
        let source = app.buttons["map-sources"]
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.tap()
        XCTAssertTrue(app.staticTexts["local-road-count"].waitForExistence(timeout: 10))
        app.buttons["סגירה"].tap()
        chooseMapControl(in: app, title: "מעבדת מסלול קבוע")
        XCTAssertTrue(app.staticTexts["סימולציה מקומית · נהיגה חיה חסומה"].waitForExistence(timeout: 8))
        app.buttons["fixed-course-roundabout"].tap()
        XCTAssertTrue(app.staticTexts["fixed-maneuver-distance"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["fixed-match-status"].label.contains("על המסלול"))
        XCTAssertTrue(app.buttons["fixed-replay-options"].exists)
        capture(app, name: "13-fixed-route-synthetic-day")
        chooseMapControl(in: app, title: "תצוגה דו־ממדית")
        chooseMapControl(in: app, title: "תצוגת לילה")
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "המפה נטענה"),
                                               object: app.buttons["map-display"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        capture(app, name: "14-fixed-route-synthetic-night")
        chooseMapControl(in: app, title: "תצוגה תלת־ממדית")
        app.buttons["fixed-replay-options"].tap()
        let resume = app.buttons["pause-fixed-replay"]
        XCTAssertTrue(resume.waitForExistence(timeout: 6))
        resume.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "הושלם"),
                                                   object: app.staticTexts["fixed-match-status"])
        XCTAssertEqual(XCTWaiter.wait(for: [completed], timeout: 24), .completed)
        app.buttons["close-fixed-replay"].tap()
        XCTAssertTrue(app.buttons["open-search"].waitForExistence(timeout: 8))
    }

    func testBundledWZDFLoadsWithoutImport() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-test-wzdf-bundled", "-reset-wzdf-persistence"]
        app.launch()
        let source = app.buttons["map-sources"]
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.tap()
        XCTAssertTrue(app.staticTexts["local-road-count"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["local-area-count"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["bundled-wzdf"].firstMatch.exists)
        XCTAssertFalse(app.buttons["local-map-import"].exists)
        app.terminate()
        app.launchArguments = ["-test-wzdf-bundled"]
        app.launch()
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.tap()
        XCTAssertTrue(app.staticTexts["local-road-count"].waitForExistence(timeout: 8))
    }

    func testWZDFZIPImportPersistsAsDefault() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-test-wzdf-persistence", "-reset-wzdf-persistence"]
        app.launch()
        let source = app.buttons["map-sources"]
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.tap()
        let fixture = app.buttons["local-map-test-zip"]
        if !fixture.isHittable { app.swipeUp() }
        XCTAssertTrue(fixture.waitForExistence(timeout: 8))
        fixture.tap()
        XCTAssertTrue(app.staticTexts["local-road-count"].waitForExistence(timeout: 10))
        app.buttons["סגירה"].tap()
        app.terminate()
        app.launchArguments = ["-test-wzdf-persistence"]
        app.launch()
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.tap()
        XCTAssertTrue(app.staticTexts["local-road-count"].waitForExistence(timeout: 8))
    }

    func testWZDFRoadLayerPreviewAndCamera() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-test-wzdf-roads", "-pause-legacy-replay-for-ui-test"]
        app.launch()
        let source = app.buttons["map-sources"]
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        source.tap()
        let fixture = app.buttons["local-map-test-fixture"]
        if !fixture.isHittable { app.swipeUp() }
        XCTAssertTrue(fixture.waitForExistence(timeout: 8))
        fixture.tap()
        XCTAssertTrue(app.staticTexts["local-road-count"].waitForExistence(timeout: 10))
        app.buttons["סגירה"].tap()
        app.buttons["open-search"].tap()
        app.buttons["show-route-28085"].tap()
        XCTAssertTrue(app.buttons["start-options"].waitForExistence(timeout: 10))
        capture(app, name: "11-wzdf-synthetic-route-day")
        chooseMapControl(in: app, title: "הגדלת המפה")
        chooseMapControl(in: app, title: "הקטנת המפה")
        app.buttons["start-options"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["live-blocked"].firstMatch.waitForExistence(timeout: 8))
        app.buttons["start-simulation"].tap()
        XCTAssertTrue(app.staticTexts["simulation-status"].waitForExistence(timeout: 12))
        pauseLegacyReplay(in: app)
        chooseMapControl(in: app, title: "תצוגה דו־ממדית")
        chooseMapControl(in: app, title: "תצוגה תלת־ממדית")
        chooseMapControl(in: app, title: "תצוגת לילה")
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "המפה נטענה"),
                                               object: app.buttons["map-display"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        capture(app, name: "12-wzdf-synthetic-route-night")
    }

    func testRacheliImportPlaybackPersistenceAndGuidance() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-test-racheli", "-reset-racheli-test-store"]
        app.launch()
        let open = app.buttons["open-racheli"]
        XCTAssertTrue(open.waitForExistence(timeout: 16))
        open.tap()
        let fixture = app.buttons["racheli-fixture"]
        XCTAssertTrue(fixture.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["racheli-import"].exists)
        fixture.tap()
        let count = app.staticTexts["racheli-count"]
        XCTAssertTrue(count.waitForExistence(timeout: 8))
        XCTAssertEqual(count.label, "5 הקלטות במכשיר")
        app.buttons["racheli-play"].tap()
        let played = app.descendants(matching: .any)["racheli-previewed"].firstMatch
        XCTAssertTrue(played.waitForExistence(timeout: 8))
        capture(app, name: "09-racheli-synthetic-playback")

        app.terminate()
        app.launchArguments = ["-test-racheli"]
        app.launch()
        XCTAssertTrue(open.waitForExistence(timeout: 16))
        open.tap()
        XCTAssertTrue(count.waitForExistence(timeout: 8))
        XCTAssertEqual(count.label, "5 הקלטות במכשיר")
        app.buttons["racheli-play"].tap()
        XCTAssertTrue(played.waitForExistence(timeout: 8))
        app.buttons["סגירה"].tap()

        app.buttons["open-search"].tap()
        app.buttons["show-route-28085"].tap()
        app.buttons["start-options"].tap()
        app.buttons["start-simulation"].tap()
        openTripOptions(in: app)
        let source = app.descendants(matching: .any)["guidance-voice-source"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        XCTAssertTrue(source.label.contains("iOS"))
        let original = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "Racheli"), object: source)
        XCTAssertEqual(XCTWaiter.wait(for: [original], timeout: 24), .completed)
        capture(app, name: "10-racheli-synthetic-navigation")
    }

    func testSeparatedComponentLabWithSyntheticInputs() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-test-component-lab"]
        app.launch()
        app.buttons["open-component-lab"].tap()
        XCTAssertTrue(app.buttons["lab-open-cache"].waitForExistence(timeout: 8))
        app.buttons["lab-demo"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["lab-decoded"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.descendants(matching: .any)["lab-point-map"].firstMatch.exists)
        capture(app, name: "08-component-lab-synthetic")
        for identifier in ["lab-audio-clips", "lab-dictionary-entries", "lab-shield"] {
            let element = app.descendants(matching: .any)[identifier].firstMatch
            for _ in 0..<4 where !element.isHittable {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.8))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.39)))
            }
            XCTAssertTrue(element.exists, "Missing \(identifier)")
        }
    }

    func testRoutePreviewAndSimulatedDeviation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing", "-pause-legacy-replay-for-ui-test"]
        app.launchArguments.append("-test-preview-roundabout")
        app.launch()
        let search = app.buttons["open-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 20))
        let mapSource = app.buttons["map-sources"]
        let mapReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "המפה נטענה"), object: mapSource)
        XCTAssertEqual(XCTWaiter.wait(for: [mapReady], timeout: 25), .completed)
        capture(app, name: "01-home")
        search.tap()
        let query = app.textFields["route-query"]
        XCTAssertTrue(query.waitForExistence(timeout: 10))
        query.tap()
        query.typeText("381")
        let preview = app.buttons["show-route-28085"]
        XCTAssertTrue(preview.exists)
        XCTAssertTrue(app.buttons["show-route-28084"].exists)
        capture(app, name: "02-search")
        preview.tap()
        let stations = app.buttons["stations"]
        XCTAssertTrue(stations.waitForExistence(timeout: 10))
        capture(app, name: "03-route")
        stations.tap()
        let firstStop = app.buttons["stop-1"]
        XCTAssertTrue(firstStop.waitForExistence(timeout: 10))
        firstStop.tap()
        let stopCode = app.descendants(matching: .any)["stop-code"].firstMatch
        XCTAssertTrue(stopCode.waitForExistence(timeout: 7))
        XCTAssertEqual(stopCode.value as? String, "60599")
        let close = app.buttons["סגירה"]
        if !close.exists { app.navigationBars["פרטי תחנה"].buttons.firstMatch.tap() }
        XCTAssertTrue(close.exists)
        close.tap()
        let start = app.buttons["start-options"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()
        XCTAssertTrue(app.descendants(matching: .any)["live-blocked"].firstMatch.waitForExistence(timeout: 8))
        let simulation = app.buttons["start-simulation"]
        XCTAssertTrue(simulation.exists)
        simulation.tap()
        XCTAssertTrue(app.staticTexts["simulation-status"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["maneuver-text"].label.contains("כיכר"))
        XCTAssertFalse(app.staticTexts["roundabout-exit"].exists)
        capture(app, name: "04-simulation")
        XCTAssertTrue(app.buttons["end-trip"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["visited-progress"].firstMatch.exists)
        let recenter = app.buttons["recenter"]
        XCTAssertFalse(recenter.exists)
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.43))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.56))
        from.press(forDuration: 0.06, thenDragTo: to)
        let loose = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "תצוגה חופשית"), object: recenter)
        XCTAssertEqual(XCTWaiter.wait(for: [loose], timeout: 8), .completed)
        recenter.tap()
        XCTAssertTrue(recenter.waitForNonExistence(timeout: 8))
        openTripOptions(in: app)
        app.buttons["simulate-deviation"].tap()
        XCTAssertTrue(app.staticTexts["חרגת ממסלול הקו"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.descendants(matching: .any)["simulation-recovered"].firstMatch.waitForExistence(timeout: 20))
        let speech = app.staticTexts["speech-count"]
        let spoken = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", "הנחיות קוליות 0"), object: speech)
        XCTAssertEqual(XCTWaiter.wait(for: [spoken], timeout: 10), .completed)
        pauseLegacyReplay(in: app)
        chooseMapControl(in: app, title: "תצוגת לילה")
        let nightMapReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "המפה נטענה"),
                                                       object: app.buttons["map-display"])
        XCTAssertEqual(XCTWaiter.wait(for: [nightMapReady], timeout: 20), .completed)
        capture(app, name: "05-night")
    }

    func testRecordedRecoveryRendersAndRejoins() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let search = app.buttons["open-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 20))
        search.tap()
        app.buttons["show-route-28085"].tap()
        app.buttons["start-options"].tap()
        let recoveryButton = app.buttons["start-recovery-simulation"]
        XCTAssertTrue(recoveryButton.waitForExistence(timeout: 10))
        recoveryButton.tap()
        XCTAssertTrue(app.staticTexts["recovery-route"].waitForExistence(timeout: 20))
        capture(app, name: "06-valhalla-recovery")
        openTripOptions(in: app)
        let rateButton = app.buttons["×12"]
        XCTAssertTrue(rateButton.waitForExistence(timeout: 10))
        rateButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.descendants(matching: .any)["simulation-recovered"].firstMatch.waitForExistence(timeout: 30))
    }

    func testOfficialHighwayExit() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["open-search"].tap()
        app.buttons["show-route-28085"].tap()
        app.buttons["start-options"].tap()
        let exit = app.buttons["start-highway-exit"]
        if !exit.isHittable { app.scrollViews.firstMatch.swipeUp() }
        exit.tap()
        let label = app.staticTexts["maneuver-text"]
        XCTAssertTrue(label.waitForExistence(timeout: 10))
        XCTAssertTrue(label.label.contains("יציאה"))
        XCTAssertTrue(app.descendants(matching: .any)["exit-side"].firstMatch.exists)
        capture(app, name: "15-official-highway-exit")
    }

    func testVerifiedLaneApproach() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.buttons["direct-jerusalem-lanes"].tap()
        let recommended = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ AND value == %@", "נתיב 4 משמאל", "מומלץ")).firstMatch
        XCTAssertTrue(recommended.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["maneuver-text"].label.contains("הצבי"))
        capture(app, name: "07-verified-lanes")
    }

    private func chooseMapControl(in app: XCUIApplication, title: String) {
        app.buttons["map-display"].tap()
        let entry = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 8))
        entry.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func pauseLegacyReplay(in app: XCUIApplication) {
        openTripOptions(in: app)
        let pause = app.buttons["pause-legacy-replay-for-ui-test"]
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["pause-legacy-replay-for-ui-test"].label.contains("המשך"))
        app.buttons["trip-options"].tap()
    }

    private func openTripOptions(in app: XCUIApplication) {
        let button = app.buttons["trip-options"]
        XCTAssertTrue(button.waitForExistence(timeout: 7))
        if button.label == "פרטי הנסיעה" { button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
    }

    private func capture(_ app: XCUIApplication, name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }
}

import XCTest

/// Captures App Store screenshots on a 6.9" simulator in demo mode. Gated so normal
/// `just test-ui` runs skip it: it only runs when the `just screenshots` recipe creates
/// the sentinel file /tmp/openmeat-shots-enabled (xcodebuild does not forward environment
/// variables to the test runner). Shots land in /tmp/openmeat-shots at native resolution.
final class ScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var shotDir: URL!

    private let tipKey = "RFX-CHICKEN#1"
    private let brisketCore = "RFX-BRISKET#0"

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard FileManager.default.fileExists(atPath: "/tmp/openmeat-shots-enabled") else {
            throw XCTSkip("Screenshot run only (run `just screenshots`).")
        }
        // A Settings app left in front makes iOS show a "◀ Settings" back link in the status bar.
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").terminate()
        app = XCUIApplication()
        shotDir = URL(fileURLWithPath: "/tmp/openmeat-shots")
        try? FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
    }

    private func shot(_ name: String) throws {
        let png = try XCTUnwrap(app.screenshot().pngRepresentation)
        try png.write(to: shotDir.appending(path: "\(name).png"))
    }

    private func launchDemo(scenario: String = "chickenFast", timeScale: Int = 120) {
        app.launchArguments = [
            "-OM_MOCK", "1", "-OM_RESET", "1", "-OM_NO_ANIMATIONS", "1",
            "-OM_SCENARIO", scenario, "-OM_TIME_SCALE", "\(timeScale)", "-OM_POLL", "0.5",
        ]
        app.launch()
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func wait(for element: XCUIElement, _ predicate: String, timeout: TimeInterval = 10) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: element)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed)
    }

    /// Lets the simulated cook run for `seconds` of real time so the graph has a curve.
    private func letCook(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "cooking")], timeout: seconds)
    }

    /// Opens the probe's target picker, accepts its default (165 °F) and waits for the ETA.
    private func setTarget(_ key: String) {
        let button = app.buttons[AccessibilityID.Live.targetButton(key)]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
        let save = app.buttons[AccessibilityID.Target.save]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        wait(for: element(AccessibilityID.Live.eta(key)), "label BEGINSWITH '~'", timeout: 30)
    }

    private func startCook(title: String = "Sunday chicken") {
        let titleField = element(AccessibilityID.StartCook.title)
        XCTAssertTrue(titleField.waitForExistence(timeout: 10))
        titleField.tap()
        titleField.typeText(title)
        let start = app.buttons[AccessibilityID.StartCook.start]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        wait(for: start, "isEnabled == true")
        start.tap()
        XCTAssertTrue(element(AccessibilityID.Live.probeCard(tipKey)).waitForExistence(timeout: 10))
        wait(for: element(AccessibilityID.Live.probeTemp(tipKey)), "label CONTAINS '°F'")
    }

    // MARK: Shots

    func testLoginShot() throws {
        app.launchArguments = ["-OM_RESET", "1", "-OM_NO_ANIMATIONS", "1"]
        app.launch()
        XCTAssertTrue(element("login.unofficial").waitForExistence(timeout: 10))
        try shot("login")
    }

    func testNewCookShot() throws {
        launchDemo(scenario: "gatewayAmbient")
        XCTAssertTrue(element(AccessibilityID.deviceBattery("RFX-GATEWAY")).waitForExistence(timeout: 10))
        try shot("new-cook")
    }

    func testLiveCookShot() throws {
        launchDemo()
        startCook()
        setTarget(tipKey)
        letCook(10) // ~35 simulated minutes in at 120×: about half an hour short of 165 °F
        try shot("live-cook")
    }

    func testSensorsShot() throws {
        launchDemo(scenario: "gatewayAmbient")
        let brisket = "RFX-BRISKET#0"
        XCTAssertTrue(element(AccessibilityID.StartCook.probeToggle(brisket)).waitForExistence(timeout: 10))
        let start = app.buttons[AccessibilityID.StartCook.start]
        wait(for: start, "isEnabled == true", timeout: 20)
        start.tap()
        XCTAssertTrue(element(AccessibilityID.Live.probeCard(brisket)).waitForExistence(timeout: 10))
        letCook(15) // let the pit ramp toward 250 °F so the graph isn't flat
        let sensorsButton = app.buttons[AccessibilityID.Live.showSensors(brisket)]
        XCTAssertTrue(sensorsButton.waitForExistence(timeout: 10))
        sensorsButton.tap()
        sleep(2) // let the toggle republish before asserting
        let values = element(AccessibilityID.Live.sensorValues(brisket))
        XCTAssertTrue(values.waitForExistence(timeout: 10))
        wait(for: values, "label CONTAINS '°'")
        try shot("sensors")
    }

    func testNotesShot() throws {
        launchDemo()
        startCook()
        setTarget(tipKey)
        letCook(4)
        app.buttons[AccessibilityID.Notes.quick("Spritzed")].tap()
        letCook(6)
        app.buttons[AccessibilityID.Notes.quick("Wrapped")].tap()
        XCTAssertTrue(element(AccessibilityID.Notes.list).staticTexts["Wrapped"].waitForExistence(timeout: 5))
        letCook(2)
        try shot("notes")
    }

    func testHistoryShot() throws {
        launchDemo()
        startCook(title: "Sunday chicken")
        setTarget(tipKey)
        letCook(10)
        app.buttons[AccessibilityID.Notes.quick("Spritzed")].tap()
        letCook(14)
        app.buttons[AccessibilityID.Live.endCook].tap()
        let alert = app.alerts["End this cook?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["End & Save"].firstMatch.tap()
        app.tabBars.buttons["History"].tap()
        let row = element(AccessibilityID.History.row("Sunday chicken"))
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(element(AccessibilityID.History.detailChart).waitForExistence(timeout: 10))
        try shot("history")
    }
}

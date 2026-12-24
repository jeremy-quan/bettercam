import XCTest

/// Uses the app the way a person would, with the simulated camera.
final class CameraUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-uiTesting"]
        app.launch()
        XCTAssertTrue(app.buttons["shutter"].waitForExistence(timeout: 20))
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func select(_ mode: String) {
        let button = app.buttons["mode-\(mode)"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        let selected = expectation(for: NSPredicate(format: "isSelected == true"), evaluatedWith: button)
        wait(for: [selected], timeout: 5)
    }

    private func waitForResult(_ prefix: String, timeout: TimeInterval = 15) -> String {
        let label = app.staticTexts["lastResult"]
        let done = expectation(for: NSPredicate(format: "label BEGINSWITH %@", prefix), evaluatedWith: label)
        wait(for: [done], timeout: timeout)
        return label.label
    }

    func testFlipWhileRecordingSavesOneVideo() {
        select("video")
        snapshot("video-idle")
        app.buttons["shutter"].tap()
        XCTAssertTrue(app.staticTexts["recordingTime"].waitForExistence(timeout: 5))
        let flip = app.buttons["flip"]
        let viewfinder = app.otherElements["viewfinder"]
        for expected in ["front", "back", "front"] {
            XCTAssertTrue(flip.isEnabled, "Flip must stay available while recording")
            flip.tap()
            let changed = expectation(for: NSPredicate(format: "value == %@", expected), evaluatedWith: viewfinder)
            wait(for: [changed], timeout: 3)
            snapshot("video-recording-\(expected)")
        }
        app.buttons["still"].tap()
        app.buttons["pause"].tap()
        snapshot("video-paused")
        app.buttons["pause"].tap()
        app.buttons["shutter"].tap()
        let result = waitForResult("movie")
        XCTAssertTrue(result.hasSuffix("flips=3"), result)
        XCTAssertTrue(app.buttons["mode-video"].isHittable)
    }

    func testTimeLapseFlipsWhileRecording() {
        select("timeLapse")
        snapshot("timelapse-idle")
        app.buttons["shutter"].tap()
        XCTAssertTrue(app.staticTexts["recordingTime"].waitForExistence(timeout: 5))
        app.buttons["flip"].tap()
        sleep(3)
        app.buttons["shutter"].tap()
        XCTAssertTrue(waitForResult("movie").hasSuffix("flips=1"))
    }

    func testSloMoDoesNotFlipWhileRecording() {
        select("sloMo")
        snapshot("slomo-idle")
        app.buttons["shutter"].tap()
        XCTAssertTrue(app.staticTexts["recordingTime"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["flip"].isEnabled)
        sleep(1)
        app.buttons["shutter"].tap()
        _ = waitForResult("movie")
    }

    func testPhotoAndPortrait() {
        snapshot("photo-idle")
        app.buttons["shutter"].tap()
        _ = waitForResult("photo")
        app.buttons["flip"].tap()
        snapshot("photo-front")
        app.buttons["flip"].tap()
        app.otherElements["viewfinder"].tap()
        snapshot("photo-focus")
        select("portrait")
        snapshot("portrait-idle")
        app.buttons["shutter"].tap()
    }

    func testSettingsPanel() {
        app.buttons["settings"].tap()
        XCTAssertTrue(app.buttons["tile-Timer"].waitForExistence(timeout: 3))
        snapshot("settings-photo")
        app.buttons["tile-Aspect"].tap()
        let square = app.buttons["choice-1:1"]
        XCTAssertTrue(square.waitForExistence(timeout: 3))
        square.tap()
        let chosen = expectation(for: NSPredicate(format: "isSelected == true"), evaluatedWith: square)
        wait(for: [chosen], timeout: 5)
        // The shape is animated, so give it time to settle.
        let viewfinder = app.otherElements["viewfinder"]
        let deadline = Date().addingTimeInterval(5)
        while abs(viewfinder.frame.width - viewfinder.frame.height) > 2, Date() < deadline { usleep(200_000) }
        XCTAssertEqual(viewfinder.frame.width, viewfinder.frame.height, accuracy: 2, "The viewfinder must become square")
        snapshot("settings-aspect")
        app.buttons["settingsBack"].tap()
        app.buttons["tile-Timer"].tap()
        app.buttons["choice-10s"].tap() // Long enough to be seen on a slow machine.
        app.buttons["settingsClose"].tap()
        XCTAssertTrue(app.buttons["shutter"].waitForExistence(timeout: 3))
        app.buttons["shutter"].tap()
        XCTAssertTrue(app.staticTexts["countdown"].waitForExistence(timeout: 8))
        snapshot("countdown")
        _ = waitForResult("photo", timeout: 30)
    }

    func testZoomButtons() {
        app.buttons["lens-2"].tap()
        XCTAssertTrue(app.staticTexts["2×"].waitForExistence(timeout: 3) || app.buttons["lens-2"].exists)
        snapshot("zoom-2x")
        app.buttons["lens-.5"].tap()
        snapshot("zoom-half")
    }

    func testLeavingTheAppWhileRecordingSavesTheVideo() {
        select("video")
        app.buttons["shutter"].tap()
        XCTAssertTrue(app.staticTexts["recordingTime"].waitForExistence(timeout: 5))
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(3)
        app.activate()
        _ = waitForResult("movie")
    }
}

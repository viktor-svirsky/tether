import XCTest

/// Another region format, and landscape (#186). Tether is iPhone only (#182), so there's no iPad test.
final class RegionAndOrientationTests: TetherUITestCase {
    override func tearDown() async throws {
        XCUIDevice.shared.orientation = .portrait
        try await super.tearDown()
    }

    /// A German region writes decimals with a comma, with the words still in English: the speeds and the
    /// data counts follow it, and they still fit the screen.
    func testAGermanRegionWritesNumbersItsWay() {
        launch(.sharing, locale: "de_DE")
        let screen = app.windows.firstMatch.frame
        // Each where it was revealed: revealing the row can scroll the speeds off a short screen.
        let down = reveal(element("traffic.download")), up = element("traffic.upload")
        XCTAssertEqual(down.label, "Download 3,2 Mbit/s")
        XCTAssertEqual(up.label, "Upload 400 kbit/s")
        XCTAssertTrue(screen.contains(down.frame) && screen.contains(up.frame), "the speeds fit the width: \(down.frame), \(up.frame)")
        let ipad = reveal(element("device.iPad"))
        XCTAssertTrue(ipad.label.contains("3,12 GB of 10 GB this month"), ipad.label)
        XCTAssertTrue(screen.contains(ipad.frame), "the row fits the width: \(ipad.frame)")
    }

    /// The day the data counts start on is a day of the month in the region's own way.
    func testAGermanRegionWritesTheResetDayItsWay() {
        launch(.sharing, arguments: ["-usage.resetDay", "15"], locale: "de_DE")
        openSettings()
        let menu = app.buttons["sharing.resetDay"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        // The region writes the numbers, the language the words: an English 15th, not a German "15.".
        XCTAssertTrue(menu.label.contains("15th"), menu.label)
    }

    /// The main screen still works turned sideways: the card says it shares and a device row can be tapped.
    func testTheMainScreenWorksInLandscape() throws {
        launch(.sharing)
        XCUIDevice.shared.orientation = .landscapeLeft
        // The app turned too, not only the device: its window is wider than tall.
        let window = app.windows.firstMatch
        let turned = expectation(for: NSPredicate { _, _ in window.frame.width > window.frame.height }, evaluatedWith: window)
        let result = XCTWaiter().wait(for: [turned], timeout: 5)
        if result != .completed, onIPhoneDuo { throw XCTSkip("the iPhone Duo simulator doesn't turn") }
        XCTAssertEqual(result, .completed, "still portrait: \(window.frame)")
        XCTAssertEqual(label(of: "status.title"), "Sharing")
        XCTAssertTrue(element("traffic.download").exists)
        // `reveal` drags by the list's portrait frame, so plain swipes here. Slow ones: a fling on a
        // small screen jumps right past the row.
        let ipad = element("device.iPad")
        for _ in 0..<6 where !ipad.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(ipad.isHittable, "the device rows can be reached sideways")
    }

    func testTurningThePhoneKeepsTheNameBeingTyped() throws {
        launch(.addDeviceDone)
        let field = app.textFields["add.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        waitUntilStill(field)
        field.typeText("Living room")

        let window = app.windows.firstMatch
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight, .portrait] {
            XCUIDevice.shared.orientation = orientation
            let resized = expectation(for: NSPredicate { _, _ in
                orientation.isLandscape ? window.frame.width > window.frame.height : window.frame.height > window.frame.width
            }, evaluatedWith: window)
            let result = XCTWaiter().wait(for: [resized], timeout: 5)
            if result != .completed, onIPhoneDuo {
                throw XCTSkip("XCUITest cannot rotate this iPhone Duo simulator. Use the Duo display checks in TESTING.md.")
            }
            XCTAssertEqual(result, .completed, "the window did not resize for \(orientation)")
            XCTAssertEqual(field.value as? String, "Living room")
            XCTAssertTrue(element("add.done").isHittable)
        }

        element("add.done").tap()
        waitUntilGone(element("add.step1"))
        XCTAssertTrue(reveal(element("device.Living room")).exists)
    }
}

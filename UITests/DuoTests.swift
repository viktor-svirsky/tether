import XCTest

/// Home on the iPhone Duo's open display. XCUITest can't pose the simulator before Xcode 27.3, so
/// open it and turn it to landscape before the run. Skipped otherwise.
final class DuoTests: TetherUITestCase {
    func testOpenInLandscapeShowsStatusAndDevicesSideBySide() throws {
        try XCTSkipUnless(onIPhoneDuo, "Only the iPhone Duo has two columns")
        launch(.sharing)
        let window = app.windows.firstMatch.frame
        try XCTSkipUnless(window.width > window.height && window.width >= 800, "Open the Duo in landscape first")

        XCTAssertEqual(app.collectionViews.count, 2)
        let left = app.collectionViews.element(boundBy: 0), right = app.collectionViews.element(boundBy: 1)
        XCTAssertTrue(left.descendants(matching: .any)["status.title"].exists, "the status is not on the left")
        XCTAssertTrue(right.buttons["device.iPad"].exists, "the devices are not on the right")
        XCTAssertLessThanOrEqual(left.frame.maxX, right.frame.minX + 1)
    }
}

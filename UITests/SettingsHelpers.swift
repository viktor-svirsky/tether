import XCTest

extension TetherUITestCase {
    /// Shows a Settings section's long help, which sits behind the (i) in the section's header (#349),
    /// and returns it. `section` names the (i), `<section>.info`, and `id` the help text.
    @discardableResult
    func showHelp(_ section: String, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let help = element(id)
        if !help.exists { reveal(element("\(section).info"), file: file, line: line).tap() }
        XCTAssertTrue(help.waitForExistence(timeout: 5), "\(id) did not show", file: file, line: line)
        return help
    }

    /// Flips one of Settings' ink switches (InkToggleStyle). Only the switch itself takes taps, at the
    /// row's right end, so a tap on the element's centre, which is the space after the label, does nothing.
    /// Scrolled into view first: a tap on a coordinate doesn't scroll, and help opened above can push
    /// the row down. On the iPhone Duo the element, and on a sheet its cell too, runs on under the
    /// status column at the screen's right, where the sheet's buttons are: the switch ends 20 points before it.
    func flip(_ toggle: XCUIElement) {
        reveal(toggle)
        let frame = toggle.frame
        let right = onIPhoneDuo ? min(frame.maxX, app.windows.firstMatch.frame.maxX - trailingInset - 20) : frame.maxX
        toggle.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: right - frame.minX - 25, dy: frame.height / 2)).tap()
    }
}

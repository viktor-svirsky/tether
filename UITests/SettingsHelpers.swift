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
    /// the row down. On the iPhone Duo the element runs on under the status column at the screen's
    /// right, past the row's cell, so the right end is the nearer of the two.
    func flip(_ toggle: XCUIElement) {
        reveal(toggle)
        let frame = toggle.frame
        let cell = list.cells.allElementsBoundByIndex.first { $0.frame.minY <= frame.midY && frame.midY <= $0.frame.maxY }
        let right = min(frame.maxX, cell?.frame.maxX ?? frame.maxX)
        toggle.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: right - frame.minX - 25, dy: frame.height / 2)).tap()
    }
}

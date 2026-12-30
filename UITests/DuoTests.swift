import XCTest

/// Home on the iPhone Duo's open display in landscape. XCUITest can't turn the simulator, so
/// turn it before the run. Skipped otherwise.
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

// Xcode 27.3 added the hinge. CI and the iOS 26 runs build with older ones.
#if compiler(>=6.4.4)
/// Home on the iPhone Duo as it opens, folds and closes. The tests set the hinge, so they pass with
/// the simulator either way up. Other iPhones skip them.
@available(iOS 27.1, *)
final class DuoFoldTests: TetherUITestCase {
    private enum Pose: CGFloat {
        case closed = 0, halfOpen = 90, open = 180
    }

    override func setUp() async throws {
        try await super.setUp()
        try XCTSkipUnless(onIPhoneDuo, "Only the iPhone Duo folds")
        set(.open)
    }

    override func tearDown() async throws {
        if onIPhoneDuo { set(.open) }
        try await super.tearDown()
    }

    private func set(_ pose: Pose) {
        XCUIDevice.shared.hinge?.angle = pose.rawValue * .pi / 180
    }

    private func waitForLists(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let lists = app.collectionViews
        let done = expectation(for: NSPredicate { _, _ in lists.count == count }, evaluatedWith: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 10), .completed,
                       "Home has \(lists.count) lists, not \(count)", file: file, line: line)
    }

    /// The status in the first list, and the devices in the second: beside it, or under it.
    func testHalfOpenShowsStatusAndDevicesApart() {
        launch(.sharing)
        set(.halfOpen)
        waitForLists(2)
        let first = app.collectionViews.element(boundBy: 0), second = app.collectionViews.element(boundBy: 1)
        XCTAssertTrue(first.descendants(matching: .any)["status.title"].exists, "the status is not in the first list")
        XCTAssertTrue(second.buttons["device.iPad"].exists, "the devices are not in the second list")
        XCTAssertTrue(second.frame.minX >= first.frame.maxX - 1 || second.frame.minY >= first.frame.maxY - 1,
                      "the lists overlap: \(first.frame) and \(second.frame)")
    }

    /// Launched on the outer display, so Home first meets the fold after a change of layout.
    func testClosingFromHalfOpenGivesOneList() async throws {
        set(.closed)
        launch(.sharing)
        for pose in [Pose.open, .halfOpen, .closed] {
            set(pose)
            try await Task.sleep(for: .seconds(2))
        }
        waitForLists(1)
    }

    func testOpenedNotesStayOpenThroughAFold() {
        launch(.manyWarnings)
        let more = app.buttons["notes.more"]
        reveal(more).tap()
        waitUntilGone(more)
        for pose in [Pose.closed, .halfOpen, .open] {
            set(pose)
            // Not the title: the list stays scrolled to where the last check left it.
            XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 10))
            assertNowhere(more, message: "the notes folded again at \(pose)")
        }
    }
}
#endif

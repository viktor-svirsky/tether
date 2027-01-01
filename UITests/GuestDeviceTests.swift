import XCTest

/// A guest's device (#525): Keep this device in Add a device and on the device's screen, and until when
/// on its row. The demos' clock stands at 6:00 PM.
final class GuestDeviceTests: TetherUITestCase {
    private let help = "After that time this config stops working and the device is removed. The proxy, if on, still lets anyone on the hotspot in."
    /// Under Keep this device while it stays for good.
    private let choose = "Choose a time to make this a guest device."
    /// Until tomorrow in the menu, which says when that is.
    private let tomorrow = "Until tomorrow, 6:00 AM"

    /// A time with iOS's narrow space before PM read as a plain one.
    private func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }

    /// A menu's choice, its time read as a plain one.
    private func choice(_ title: String) -> XCUIElement {
        let narrow = title.replacingOccurrences(of: " AM", with: "\u{202F}AM")
        return app.buttons.matching(NSPredicate(format: "label IN %@", [title, narrow])).firstMatch
    }

    /// Keep this device, then a choice from its menu.
    private func pick(_ length: String, from id: String) {
        let keep = element(id)
        waitUntilStill(keep)
        keep.tap()
        XCTAssertTrue(choice(length).waitForExistence(timeout: 5), length)
        choice(length).tap()
        waitUntilGone(choice(length))
    }

    private func waitForLabel(_ element: XCUIElement, containing part: String, file: StaticString = #filePath, line: UInt = #line) {
        let done = expectation(for: NSPredicate { _, _ in element.exists && self.plain(element.label).contains(part) }, evaluatedWith: element)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 5), .completed,
                       "\(part) not in \(element.exists ? element.label : "nothing")", file: file, line: line)
    }

    func testADeviceIsKeptAlwaysUntilATimeIsPickedOnItsScreen() throws {
        launch(.sharing)
        openDevice("iPad")
        let keep = reveal(element("device.keep"))
        XCTAssertTrue(keep.label.contains("Keep this device"), keep.label)
        XCTAssertTrue(keep.label.contains("Always"), keep.label)
        let footer = staticText("device.guestFooter")
        XCTAssertEqual(reveal(footer).label, choose)
        keep.tap()
        for length in ["Always", "For 1 hour", tomorrow] {
            XCTAssertTrue(choice(length).waitForExistence(timeout: 5), length)
        }
        XCTAssertTrue(choice("Always").isSelected, "what's set has the checkmark")
        XCTAssertFalse(choice("For 1 hour").isSelected)
        app.buttons["For 1 hour"].tap()
        waitForLabel(keep, containing: "Until 7:00 PM")
        XCTAssertEqual(footer.label, help)
        keep.tap()
        XCTAssertTrue(choice("Always").waitForExistence(timeout: 5))
        XCTAssertFalse(choice("Always").isSelected)
        XCTAssertFalse(choice("For 1 hour").isSelected, "a saved time isn't one of the choices")
        app.buttons["For 1 hour"].tap()
        waitUntilGone(app.buttons["For 1 hour"])
        try audit(only: "device.keep")
        // The status keeps its word, and the guest line is under it.
        reveal(element("device.guest"))
        XCTAssertEqual(staticText("device.status").label, "Connected")
        XCTAssertEqual(plain(staticText("device.guest").label), "Guest until 7:00 PM")
        try audit(only: "device.guest")
        goBack(to: "Tether")
        let row = reveal(element("device.iPad"))
        XCTAssertTrue(plain(row.label).contains("Guest until 7:00 PM"), row.label)
        XCTAssertTrue(row.label.contains("Connected"), row.label)
    }

    func testUntilTomorrowSaysTomorrowAndAlwaysTakesItBack() {
        launch(.sharing)
        openDevice("iPad")
        reveal(element("device.keep"))
        pick(tomorrow, from: "device.keep")
        waitForLabel(element("device.keep"), containing: "Until tomorrow, 6:00 AM")
        reveal(element("device.guest"))
        XCTAssertEqual(plain(staticText("device.guest").label), "Guest until tomorrow, 6:00 AM")
        reveal(element("device.keep"))
        pick("Always", from: "device.keep")
        waitForLabel(element("device.keep"), containing: "Always")
        waitUntilGone(element("device.guest"))
    }

    func testAPausedGuestSaysBoth() {
        launch(.guest)
        openDevice("iPad")
        let pause = reveal(element("device.pause"))
        pause.tap()
        app.buttons["For 1 hour"].tap()
        let status = staticText("device.status")
        waitForLabel(status, containing: "Paused until ")
        XCTAssertEqual(plain(label(of: "device.guest")), "Guest until 7:00 PM")
        goBack(to: "Tether")
        let row = reveal(element("device.iPad"))
        XCTAssertTrue(plain(row.label).contains("Paused until 7:00 PM"), row.label)
        XCTAssertTrue(plain(row.label).contains("Guest until 7:00 PM"), row.label)
    }

    func testOnceADeviceConnectsAddADeviceKeepsItForAWhile() throws {
        launch(.addDeviceDone)
        XCTAssertTrue(element("add.step1").waitForExistence(timeout: 5))
        lowerTheKeyboard()
        let keep = element("add.keep")
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        XCTAssertTrue(keep.label.contains("Always"), keep.label)
        XCTAssertEqual(label(of: "add.guestHelp"), choose)
        pick("For 1 hour", from: "add.keep")
        waitForLabel(keep, containing: "Until 7:00 PM")
        XCTAssertEqual(label(of: "add.guestHelp"), help)
        XCTAssertEqual(label(of: "add.result"), "Connected", "the sheet stays as it was")
        try audit(only: "add.")
        element("add.done").tap()
        waitUntilGone(element("add.step1"))
        let row = reveal(element("device.iPad"))
        XCTAssertTrue(plain(row.label).contains("Guest until 7:00 PM"), row.label)
    }

    /// The keyboard comes up by itself for the name, and its Done closes the sheet, so a choice under it
    /// would never be seen.
    func testKeepThisDeviceIsInSightWhileTheNameIsTyped() {
        launch(.addDeviceDone)
        let field = app.textFields["add.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        waitUntilStill(field)
        let keep = element("add.keep")
        XCTAssertTrue(keep.exists)
        XCTAssertLessThanOrEqual(keep.frame.maxY, element("add.done").frame.minY, "above Done and the keyboard")
        XCTAssertGreaterThanOrEqual(keep.frame.minY, app.navigationBars.firstMatch.frame.maxY, "below the bar")
        field.typeText("Anna's laptop")
        pick("For 1 hour", from: "add.keep")
        waitForLabel(keep, containing: "Until 7:00 PM")
        XCTAssertEqual(field.value as? String, "Anna's laptop", "the name typed stays")
        element("add.done").tap()
        waitUntilGone(element("add.step1"))
        let row = reveal(element("device.Anna's laptop"))
        XCTAssertTrue(plain(row.label).contains("Guest until 7:00 PM"), row.label)
    }

    /// All of the box, not only the words in it.
    func testTheWholeKeepBoxOpensItsMenu() {
        launch(.addDeviceDone)
        XCTAssertTrue(element("add.step1").waitForExistence(timeout: 5))
        lowerTheKeyboard()
        let box = element("add.keepBox")
        XCTAssertTrue(box.waitForExistence(timeout: 5))
        let edges: [(String, (CGSize) -> CGVector)] = [
            ("top", { CGVector(dx: $0.width / 2, dy: 4) }), ("bottom", { CGVector(dx: $0.width / 2, dy: $0.height - 4) }),
            ("left", { CGVector(dx: 5, dy: $0.height / 2) }), ("right", { CGVector(dx: $0.width - 5, dy: $0.height / 2) }),
        ]
        for (edge, point) in edges {
            waitUntilStill(box)
            box.coordinate(withNormalizedOffset: .zero).withOffset(point(box.frame.size)).tap()
            XCTAssertTrue(app.buttons["For 1 hour"].waitForExistence(timeout: 3), "a tap near the \(edge) edge")
            app.buttons["Always"].tap()
            waitUntilGone(app.buttons["For 1 hour"])
        }
    }

    func testAGuestTimeThatCantBeSavedSaysSoAndStaysAlways() {
        launch(.addDeviceDoneUnsaved)
        XCTAssertTrue(element("add.step1").waitForExistence(timeout: 5))
        lowerTheKeyboard()
        XCTAssertTrue(element("add.keep").waitForExistence(timeout: 5))
        pick("For 1 hour", from: "add.keep")
        XCTAssertTrue(staticText("add.guestProblem").waitForExistence(timeout: 5))
        XCTAssertEqual(staticText("add.guestProblem").label, "The guest time couldn't be saved. It stays until you remove it.")
        XCTAssertTrue(element("add.keep").label.contains("Always"), element("add.keep").label)
    }

    /// The `guestEnds` demo's iPad goes 20 seconds after launch, with a new config being given to it.
    func testAtItsTimeTheDeviceGoesWithItsScreenAndItsNewConfig() throws {
        launch(.guestEnds)
        openDevice("iPad")
        reveal(element("device.newConfig")).tap()
        XCTAssertTrue(element("add.step1").waitForExistence(timeout: 5))
        waitUntilGone(element("add.step1"), timeout: 40)
        waitUntilGone(app.navigationBars["iPad"])
        XCTAssertTrue(element("status.title").waitForExistence(timeout: 5))
        assertNowhere(element("device.iPad"))
        XCTAssertTrue(reveal(element("device.Windows PC")).exists)
        // Home says why it's gone, until Got it.
        let note = reveal(staticText("note.guestEnded"))
        XCTAssertEqual(plain(note.label), "iPad's guest time ended today at 7:00 PM. It was removed.")
        try audit(only: "note.guestEnded")
        reveal(element("note.guestEnded.gotIt")).tap()
        waitUntilGone(note)
    }

    /// The name's keyboard covers what's under it. A drag on the sheet lowers it, and more of them
    /// bring the sheet's end up.
    private func lowerTheKeyboard() {
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let window = app.windows.firstMatch
        func drag(from: CGFloat, to: CGFloat) {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: from))
                .press(forDuration: 0.1, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: to)))
        }
        drag(from: 0.4, to: 0.5)
        waitUntilGone(app.keyboards.firstMatch)
        for _ in 0..<4 { drag(from: 0.6, to: 0.2) }
        waitUntilStill(element("add.done"))
    }
}

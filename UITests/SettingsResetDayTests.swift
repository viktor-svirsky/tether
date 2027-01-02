import XCTest

/// Settings > Data: the day the data counts and limits start over (#187), how the screens name the
/// count then, and the export of each day's data (#348). The periods themselves are covered by the unit
/// tests (MonthlyUsageTests, LimitTests), and the words by FormatTests.
final class SettingsResetDayTests: TetherUITestCase {
    static let footer = "Data counts start again on this day each month. Set it to your plan's billing day so the limits match your carrier."
    /// Starts the demo on the 15th. Read through the launch arguments, so the menu can't change it.
    private let onThe15th = ["-usage.resetDay", "15"]
    private let accessibilityXL = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"]

    private func says(_ menu: XCUIElement, _ choice: String) -> Bool {
        menu.label.contains(choice) || value(of: menu) == choice
    }

    /// At the largest text size the day sits under the row's name and note, and picking one still
    /// moves the count (the Data limit's and the idle stop's rows are the same control).
    func testAtTheLargestTextSizeTheDaySitsUnderItsName() {
        launch(.sharing, arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        openSettings()
        let menu = reveal(app.buttons["sharing.resetDay"].firstMatch, maxSwipes: 40)
        add(screenshot("settings-reset-day-largest"))
        XCTAssertEqual(menu.label, "Data counts reset on, Set it to your plan's billing day.")
        XCTAssertEqual(value(of: menu), "1st")
        XCTAssertGreaterThan(menu.frame.width, app.windows.firstMatch.frame.width * 0.6, "the row's width")
        menu.tap()
        XCTAssertTrue(app.buttons["2nd"].waitForExistence(timeout: 5))
        app.buttons["2nd"].tap()
        waitUntilGone(app.buttons["3rd"])
        XCTAssertEqual(value(of: menu), "2nd")
    }

    /// The 1st at first, the first choices in order, and the choice kept. The demo's day is
    /// October 17, so a change to the 15th ends the running count on November 15 (see
    /// MonthlyUsage.setResetDay), and the screens say so as soon as Settings closes.
    func testDataCountsResetOnIsAMenuKeptAfterClosing() throws {
        launch(.sharing)
        openSettings()
        let menu = app.buttons["sharing.resetDay"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        XCTAssertTrue(menu.label.contains("Data counts reset on"), menu.label)
        XCTAssertTrue(menu.label.contains("Set it to your plan's billing day."), menu.label)
        XCTAssertTrue(sectionHeader("Data").exists)
        XCTAssertTrue(says(menu, "1st"), "the 1st at first: \(menu.label)")
        XCTAssertEqual(showHelp("data", "data.footer").label, Self.footer)
        add(screenshot("settings-reset-day"))
        try audit()
        // The help opened above pushes the row off a small iPhone's screen.
        reveal(menu).tap()
        for choice in ["1st", "2nd", "3rd", "4th"] {
            XCTAssertTrue(app.buttons[choice].waitForExistence(timeout: 3), choice)
        }
        // A menu this long scrolls, and a drag in a menu picks what it ends on, so the test stays with
        // the choices in view. Last day has its own test below.
        app.buttons["15th"].tap()
        waitUntilGone(app.buttons["2nd"])
        XCTAssertTrue(says(menu, "15th"), "kept: \(menu.label)")
        app.buttons["settings.done"].tap()
        let ipad = reveal(element("device.iPad"))
        XCTAssertTrue(ipad.label.contains("3.12 GB of 10 GB since Oct 1"), "not this month any more: \(ipad.label)")
        XCTAssertFalse(ipad.label.contains("since Oct 15"), "the running count started on October 1: \(ipad.label)")
        openDevice("iPad")
        let meter = reveal(element("device.thisMonth")).label
        XCTAssertTrue(meter.contains("3.12 GB of 10 GB since Oct 1") && meter.contains("Resets on November 15"), meter)
        XCTAssertFalse(meter.contains("since Oct 15"), meter)
        goBack(to: "Tether")
        openSettings()
        XCTAssertTrue(says(app.buttons["sharing.resetDay"].firstMatch, "15th"), "kept after closing: \(menu.label)")
    }

    /// Saved as 31, the last day shows as Last day, and the count runs from the last day of the
    /// month before: September 30 for the demo's October 17.
    func testLastDayIs31() {
        launch(.sharing, arguments: ["-usage.resetDay", "31"])
        XCTAssertTrue(reveal(element("device.iPad")).label.contains("3.12 GB of 10 GB since Sep 30"))
        openSettings()
        let menu = app.buttons["sharing.resetDay"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        XCTAssertTrue(says(menu, "Last day"), menu.label)
    }

    /// On the 15th, a device's row and screen count since October 15, and the limit's words name
    /// November 15. The iPad used 875 MB of its 3.12 GB on those days. The screen passes the audit.
    func testAnotherDaySaysSinceItOnTheDevice() throws {
        launch(.sharing, arguments: onThe15th)
        let ipad = reveal(element("device.iPad"))
        XCTAssertTrue(ipad.label.contains("875 MB of 10 GB since Oct 15"), ipad.label)
        XCTAssertTrue(reveal(element("device.Windows PC")).label.contains("Nothing used since Oct 15"))
        openDevice("iPad")
        let meter = reveal(element("device.thisMonth")).label
        XCTAssertTrue(meter.contains("875 MB of 10 GB since Oct 15") && meter.contains("Resets on November 15"), meter)
        XCTAssertFalse(meter.contains("this month"), meter)
        let lastPeriod = reveal(element("device.lastMonth")).label
        XCTAssertTrue(lastPeriod.contains("Sep 15 to Oct 14") && !lastPeriod.contains("Last month"), lastPeriod)
        add(screenshot("device-day-15"))
        // The card says when it resets, so the footer doesn't say it again (L7).
        XCTAssertEqual(reveal(element("device.limitFooter")).label,
                       "Counts data both ways. When iPad reaches it, Tether pauses iPad until the count resets. You can resume it sooner.")
        try audit(only: "device.")
        goBack(to: "Tether")
        openDevice("Windows PC")
        XCTAssertEqual(reveal(element("device.thisMonth")).label, "Nothing used since Oct 15")
    }

    /// The same at an accessibility text size: the words wrap and stay whole.
    func testAnotherDayAtALargeTextSize() {
        launch(.sharing, arguments: onThe15th + accessibilityXL)
        reveal(element("device.iPad"), maxSwipes: 30).tap()
        XCTAssertTrue(app.navigationBars["iPad"].waitForExistence(timeout: 5))
        let meter = reveal(element("device.thisMonth"), maxSwipes: 30).label
        XCTAssertTrue(meter.contains("since Oct 15") && meter.contains("Resets on November 15"), meter)
        XCTAssertTrue(reveal(element("device.lastMonth"), maxSwipes: 30).label.contains("Sep 15 to Oct 14"))
        reveal(element("device.thisMonth"), maxSwipes: 30)
        add(screenshot("device-day-15-large-text"))
        goBack(to: "Tether")
        // At this size the ⋯ button's row scrolls away with the list.
        reveal(element("settings.open"), maxSwipes: 30).tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let menu = reveal(app.buttons["sharing.resetDay"].firstMatch, maxSwipes: 30)
        XCTAssertTrue(says(menu, "15th"), menu.label)
        add(screenshot("settings-reset-day-large-text"))
    }

    /// The days of every device, as a file through the share sheet (#348). What's in it is covered by
    /// the unit tests (UsageCSVTests).
    func testExportDataPerDayOpensTheShareSheet() throws {
        launch(.sharing)
        openSettings()
        let export = reveal(app.buttons["data.export"].firstMatch)
        XCTAssertTrue(export.label.contains("Export data per day"), export.label)
        XCTAssertTrue(export.label.contains("A CSV file with the bytes each device used each day, removed devices too."), export.label)
        add(screenshot("settings-export"))
        try audit(only: "data.")
        export.tap()
        let sheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "no share sheet:\n\(app.debugDescription)")
        let title = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Tether data per day")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), "the sheet names the file")
        add(screenshot("settings-export-share-sheet"))
    }

    /// With no days, or days that can't be read, the row says so and has nothing to tap.
    func testWithNoDaysThereIsNothingToExport() throws {
        for (scenario, note) in [(Scenario.waiting, "Nothing to export yet. Each day a device uses Tether from now on counts."),
                                 (.historyUnreadable, "Tether can't read the days it saved right now. It tries again by itself.")] {
            launch(scenario)
            openSettings()
            let row = reveal(element("data.noExport"))
            XCTAssertTrue(row.label.contains("Export data per day") && row.label.contains(note), row.label)
            XCTAssertFalse(app.buttons["data.export"].exists, "\(scenario)")
            try audit(only: "data.")
            app.terminate()
        }
    }

    /// At a large text size the row's words wrap and stay whole.
    func testTheExportFitsWithLargeText() throws {
        launch(.sharing, arguments: accessibilityXL)
        openSettings()
        let export = reveal(app.buttons["data.export"].firstMatch, maxSwipes: 30)
        add(screenshot("settings-export-large-text"))
        XCTAssertTrue(export.isHittable)
        try audit(types: [.textClipped], only: "data.")
    }
}

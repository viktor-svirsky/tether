import XCTest

/// The total data limit's screens (#512).
final class TotalLimitScreenTests: TetherUITestCase {
    /// The demo's devices have used 3.5 GB this month: a limit under it blocks at once, so it asks first.
    func testSettingTheTotalLimitInSettingsAsksBeforeItBlocks() {
        launch(.sharing)
        openSettings()
        let card = reveal(element("data.total"))
        XCTAssertFalse(card.label.contains(" of "), card.label)
        pick("50 GB")
        XCTAssertTrue(reveal(element("data.total")).label.contains("of 50 GB this month"), element("data.total").label)

        let ask = app.alerts.matching(NSPredicate(format: "label BEGINSWITH %@", "Tether already used")).firstMatch
        typeLimit("1")
        XCTAssertTrue(ask.waitForExistence(timeout: 5), "no question before blocking")
        XCTAssertTrue(ask.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "With a 1 GB total limit nothing gets through now")).firstMatch.exists)
        ask.buttons["Cancel"].tap()
        XCTAssertTrue(reveal(element("data.total")).label.contains("of 50 GB"), element("data.total").label)
        XCTAssertFalse(element("data.totalState").exists)

        typeLimit("1")
        XCTAssertTrue(ask.waitForExistence(timeout: 5))
        ask.buttons["Set the limit and block"].tap()
        let state = reveal(element("data.totalState"))
        XCTAssertTrue(state.label.hasPrefix("The total data limit is reached"), state.label)
        app.buttons["settings.done"].tap()
        XCTAssertTrue(app.staticTexts["Total limit reached"].waitForExistence(timeout: 5), "Home doesn't say it's blocked")
    }

    /// At the largest text size, with a typed amount in the menu, the limit's row stays in its place.
    func testAtTheLargestTextSizeTheLimitStaysInItsRow() {
        launch(.totalNear, arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        openSettings()
        let menu = reveal(app.buttons["data.totalLimit"].firstMatch, maxSwipes: 60)
        add(screenshot("settings-total-limit-largest"))
        let above = element("data.totalState")
        XCTAssertGreaterThanOrEqual(menu.frame.minY, above.frame.maxY - 1, "over the line above")
        menu.tap()
        XCTAssertTrue(app.buttons["None"].waitForExistence(timeout: 5), "the menu opens")
    }

    func testBlockedHomeLiftsOnlyWhenConfirmed() {
        launch(.totalBlocked)
        XCTAssertEqual(label(of: "status.title"), "Total limit reached")
        XCTAssertTrue(text(startingWith: "Nothing gets through until").exists)
        XCTAssertTrue(reveal(element("device.iPad")).label.contains("Kept out, total limit"), element("device.iPad").label)

        let ask = app.alerts["Lift the total limit?"]
        reveal(element("status.lift")).tap()
        XCTAssertTrue(ask.waitForExistence(timeout: 5))
        XCTAssertTrue(ask.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Devices with their own pause or limit stay paused")).firstMatch.exists)
        ask.buttons["Cancel"].tap()
        XCTAssertEqual(label(of: "status.title"), "Total limit reached")

        reveal(element("status.lift")).tap()
        XCTAssertTrue(ask.waitForExistence(timeout: 5))
        ask.buttons["Lift the limit"].tap()
        waitUntilGone(element("status.lift"))
        XCTAssertTrue(reveal(element("total.lifted")).label.hasPrefix("The total limit is lifted until"), element("total.lifted").label)
        XCTAssertTrue(reveal(element("device.iPad")).label.contains("Connected"), element("device.iPad").label)
    }

    func testNearTheTotalLimitHomeSaysSo() {
        launch(.totalNear)
        XCTAssertTrue(reveal(element("total.near")).label.hasPrefix("Near the total limit:"), element("total.near").label)
        assertNowhere(element("status.lift"), message: "only when blocked")
    }

    func testADeviceAndAddADeviceSayTheTotalKeepsThemOut() {
        launch(.totalBlocked)
        openDevice("iPad")
        XCTAssertEqual(staticText("device.status").label, "Kept out")
        XCTAssertTrue(staticText("device.statusDetail").label.hasPrefix("The total data limit is reached"), staticText("device.statusDetail").label)
        goBack(to: "Tether")
        openAddDevice()
        XCTAssertTrue(element("add.total").exists, "Add a device doesn't say the total keeps it out")
    }

    func testAUnsavedTotalLimitSaysSo() {
        launch(.qrCodeUnsaved)
        openSettings()
        pick("5 GB")
        XCTAssertTrue(reveal(element("data.totalProblem")).exists)
        XCTAssertFalse(reveal(element("data.total")).label.contains("5 GB"), element("data.total").label)
    }

    func testTheTotalLimitScreensPassTheAccessibilityAudit() throws {
        launch(.totalBlocked)
        try audit()
        openDevice("iPad")
        try audit()
        goBack(to: "Tether")
        openSettings()
        reveal(element("data.totalLimit"))
        try audit(types: structuralAudit)
        try audit(only: "data.total")
    }

    func testDarkModeBlockedHomePassesTheContrastAudit() throws {
        XCUIDevice.shared.appearance = .dark
        launch(.totalBlocked)
        try audit()
    }

    private func pick(_ choice: String) {
        reveal(app.buttons["data.totalLimit"].firstMatch).tap()
        XCTAssertTrue(app.buttons[choice].waitForExistence(timeout: 3), choice)
        app.buttons[choice].tap()
    }

    private func typeLimit(_ gigabytes: String) {
        pick("Other amount")
        let alert = app.alerts["Total limit"]
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        let amount = alert.textFields.firstMatch
        amount.tap()
        // The field holds the current limit, when there is one.
        let now = value(of: amount)
        if !now.isEmpty, now != amount.placeholderValue {
            amount.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: now.count))
        }
        amount.typeText(gigabytes)
        alert.buttons["Set"].tap()
    }
}

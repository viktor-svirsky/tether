import XCTest

/// A device's and the proxy's schedule (#347): its row under Pause, and the sheet that picks it. When
/// it pauses is covered by Tests/ScheduleTests.swift. A demo's clock stands at 6:00 PM on a Saturday.
final class ScheduleUITests: TetherUITestCase {
    private func openSchedule(_ id: String = "device") {
        let row = reveal(element("\(id).schedule"))
        waitUntilStill(row)
        row.tap()
        XCTAssertTrue(app.navigationBars["Schedule"].waitForExistence(timeout: 5), "the schedule's sheet did not open")
    }

    private var onSwitch: XCUIElement { app.switches["schedule.on"].firstMatch }

    private func save() {
        element("schedule.save").tap()
        waitUntilGone(app.navigationBars["Schedule"])
    }

    /// The row's words, with the narrow space some versions put before PM as a plain one.
    private func row(_ id: String = "device") -> String {
        label(of: "\(id).schedule").replacingOccurrences(of: "\u{202F}", with: " ")
    }

    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testADevicesScheduleIsPickedOnItsSheetAndSaidOnItsRow() {
        launch(.sharing)
        openDevice("iPad")
        XCTAssertTrue(row().contains("Off"), row())
        XCTAssertGreaterThan(element("device.schedule").frame.minY, element("device.pause").frame.maxY, "under Pause")
        shoot("1-row-off")
        openSchedule()
        XCTAssertEqual(value(of: onSwitch), "0", "off at first")
        assertNowhere(element("schedule.from"), element("schedule.day.1"))
        XCTAssertTrue(element("schedule.help").exists)
        shoot("2-sheet-off")
        flip(onSwitch)
        XCTAssertTrue(element("schedule.from").waitForExistence(timeout: 5))
        shoot("2-sheet")
        save()
        XCTAssertTrue(row().contains("10:00 PM–7:00 AM, every day"), row())
        XCTAssertEqual(staticText("device.status").label, "Connected", "6 PM is outside it")
        shoot("3-row-every-night")

        openSchedule()
        XCTAssertEqual(value(of: onSwitch), "1", "kept")
        flip(app.switches["schedule.day.1"].firstMatch)
        flip(app.switches["schedule.day.7"].firstMatch)
        shoot("4-sheet-days")
        save()
        XCTAssertTrue(row().contains("Mon, Tue, Wed, Thu, Fri"), row())

        openSchedule()
        flip(reveal(onSwitch))
        save()
        XCTAssertTrue(row().contains("Off"), row())
    }

    func testAWindowThatHoldsPausesAtOnceAndResumeLetsItThrough() {
        launch(.sharing)
        openDevice("iPad")
        openSchedule()
        flip(onSwitch)
        // From 10 PM to 5 PM, so 6 PM is inside.
        let from = app.datePickers["schedule.from"].firstMatch
        XCTAssertTrue(from.waitForExistence(timeout: 5))
        from.buttons.firstMatch.tap()
        let hour = app.pickerWheels.element(boundBy: 0)
        XCTAssertTrue(hour.waitForExistence(timeout: 5))
        hour.adjust(toPickerWheelValue: "5")
        // Outside the wheels closes them. The window's size, since the app's keeps the outer display's
        // orientation on an open iPhone Duo.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
        waitUntilGone(hour)
        save()
        let status = staticText("device.status")
        XCTAssertEqual(status.label.replacingOccurrences(of: "\u{202F}", with: " "), "Paused until tomorrow, 7:00 AM")
        XCTAssertEqual(staticText("device.statusDetail").label, "It connects again then, or when you resume it.")
        shoot("5-paused-by-schedule")
        reveal(element("device.resume")).tap()
        XCTAssertTrue(element("device.pause").waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "Connected")
    }

    func testNoDaysCantBeSavedAndCancelKeepsWhatWasThere() {
        launch(.sharing)
        openDevice("iPad")
        openSchedule()
        flip(onSwitch)
        for day in 1...7 {
            flip(reveal(app.switches["schedule.day.\(day)"].firstMatch))
        }
        XCTAssertEqual(reveal(staticText("schedule.problem")).label, "Pick at least one day.")
        XCTAssertFalse(element("schedule.save").isEnabled)
        element("schedule.cancel").tap()
        waitUntilGone(app.navigationBars["Schedule"])
        XCTAssertTrue(row().contains("Off"), row())
    }

    func testTheProxyHasAScheduleUnderPause() {
        launch(.proxy)
        reveal(element("proxy.row")).tap()
        XCTAssertTrue(app.navigationBars["Proxy"].waitForExistence(timeout: 5))
        XCTAssertTrue(row("proxy").contains("Off"), row("proxy"))
        XCTAssertGreaterThan(element("proxy.schedule").frame.minY, element("proxy.pause").frame.maxY, "under Pause")
        openSchedule("proxy")
        flip(onSwitch)
        save()
        XCTAssertTrue(row("proxy").contains("10:00 PM–7:00 AM, every day"), row("proxy"))
        shoot("6-proxy-row")
    }

    func testTheSheetPassesTheAccessibilityAuditInBothAppearances() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.sharing)
            openDevice("iPad")
            openSchedule()
            flip(onSwitch)
            XCTAssertTrue(element("schedule.from").waitForExistence(timeout: 5))
            // The screen behind a sheet on a short iPhone is left visible and dimmed.
            try audit(underSheet: true, only: "schedule.")
            shoot("7-sheet-\(appearance == .dark ? "dark" : "light")")
            app.terminate()
        }
    }

    func testLargeTextKeepsTheRowAndTheSheetUsable() {
        launch(.sharing, arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        reveal(element("device.iPad"), maxSwipes: 30).tap()
        XCTAssertTrue(app.navigationBars["iPad"].waitForExistence(timeout: 5))
        let row = reveal(element("device.schedule"), maxSwipes: 30)
        waitUntilStill(row)
        shoot("8-row-large-text")
        row.tap()
        XCTAssertTrue(app.navigationBars["Schedule"].waitForExistence(timeout: 5))
        flip(reveal(onSwitch, maxSwipes: 30))
        XCTAssertTrue(reveal(element("schedule.from"), maxSwipes: 30).isHittable)
        shoot("9-sheet-large-text")
        XCTAssertTrue(element("schedule.save").isHittable)
    }
}

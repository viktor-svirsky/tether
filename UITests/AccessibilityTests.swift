import XCTest

/// Accessibility: the system audit on the screens, Dynamic Type at an accessibility size, and dark mode.
final class AccessibilityTests: TetherUITestCase {
    // MARK: audit

    func testMainScreenPassesTheAccessibilityAudit() throws {
        launch(.sharing)
        try audit()
    }

    func testLowerPartOfTheMainScreenPassesTheStructuralAudit() throws {
        launch(.sharing)
        reveal(element("add.open"))
        try audit(types: structuralAudit)
    }

    // MARK: Dynamic Type

    private let accessibilityXL = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"]
    private let largestText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    func testLargeTextKeepsTheKeyTexts() {
        assertKeyTextsFit(textSize: accessibilityXL)
    }

    func testLargestTextKeepsTheKeyTexts() {
        assertKeyTextsFit(textSize: largestText)
    }

    private func assertKeyTextsFit(textSize: [String]) {
        launch(.sharing, arguments: textSize)
        let window = app.windows.firstMatch.frame
        for id in ["status.title", "status.headline"] {
            let e = element(id)
            XCTAssertTrue(e.waitForExistence(timeout: 5), id)
            XCTAssertFalse(e.label.isEmpty, id)
            XCTAssertGreaterThan(e.frame.height, 10, "\(id) collapsed")
            XCTAssertGreaterThan(e.frame.width, 40, "\(id) collapsed")
            XCTAssertGreaterThanOrEqual(e.frame.minX, window.minX - 1, "\(id) is cut off on the left")
            XCTAssertLessThanOrEqual(e.frame.maxX, window.maxX + 1, "\(id) is cut off on the right")
        }
        XCTAssertEqual(label(of: "status.headline"), "1 device connected")
    }

    func testLargeTextWrapsInsteadOfShrinking() {
        launch(.sharing)
        let normal = element("status.headline").frame.height
        app.terminate()
        launch(.sharing, arguments: accessibilityXL)
        let large = element("status.headline").frame.height
        XCTAssertGreaterThan(large, normal * 1.5, "the headline should grow with the text size, not stay the same")
    }

    // MARK: dark mode

    func testDarkModeShowsTheMainScreenAndPassesTheContrastAudit() throws {
        XCUIDevice.shared.appearance = .dark
        launch(.sharing)
        XCTAssertEqual(label(of: "status.headline"), "1 device connected")
        try audit()
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Main screen, dark mode"
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The waiting screen has its own texts, the Settings link and the Add a device button, so it
    /// gets its own audit.
    func testWaitingScreenPassesTheAccessibilityAudit() throws {
        launch(.waiting)
        try audit()
    }

    /// The speeds are ink and the secondary colour on the card, checked where they show, in both appearances.
    func testTrafficSpeedsPassTheContrastAudit() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.sharing)
            reveal(element("traffic.upload"))
            try audit(types: .contrast, only: "traffic.")
            app.terminate()
        }
    }

    /// At the largest text size the two speeds stack, so each stays on one line (#176). Side by side
    /// they broke over three lines each, which made the row at least three lines tall.
    func testTheSpeedsStackAtTheLargestTextSize() throws {
        launch(.sharing, arguments: largestText)
        let down = reveal(element("traffic.download"))
        let up = element("traffic.upload")
        XCTAssertGreaterThanOrEqual(up.frame.minY, down.frame.maxY - 1, "upload under download: \(down.frame), \(up.frame)")
        // A speed that doesn't fit shrinks rather than break, so each is at most one line tall.
        let line = UIFont.preferredFont(forTextStyle: .title1,
                                        compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)).lineHeight
        for speed in [down, up] {
            XCTAssertLessThan(speed.frame.height, 1.5 * line, "one line: \(speed.frame), line \(line)")
            XCTAssertLessThanOrEqual(speed.frame.maxX, app.windows.firstMatch.frame.maxX)
        }
        try audit(types: [.textClipped], only: "traffic.")
    }

    /// At the largest text size the peak under the graph is one line however wide it is: "PEAK", the
    /// value, "30 S", three lines, never the value broken over two (#406).
    func testTheGraphsPeakStaysOneLineAtTheLargestTextSize() {
        launch(.sharing, arguments: largestText + ["-demoDownSpeed", "123400000"])
        let graph = reveal(element("traffic.history"))
        waitUntilStill(graph)
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let size = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).pointSize
        let line = UIFont.monospacedSystemFont(ofSize: size, weight: .regular).lineHeight
        // The plot's capped height, the gap under it, three lines and the gaps between them.
        let expected = 160 + 14 + 3 * line + 2 * 4
        XCTAssertLessThan(graph.frame.height, expected + line / 2, "a line more than PEAK, the value and 30 S: \(graph.frame.height), line \(line)")
    }

    // MARK: devices and the QR code

    /// The button and the sheet's steps and Share file button get the full audit, in both appearances.
    func testAddDevicePassesTheAccessibilityAuditInBothAppearances() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.sharing)
            XCTAssertTrue(reveal(element("add.open")).isHittable)
            try audit(only: "add.")
            openAddDevice()
            // On a short screen like the iPhone Duo's, the main screen shows above the sheet.
            try audit(underSheet: onIPhoneDuo)
            reveal(addDeviceKind(.android)).tap()
            XCTAssertTrue(reveal(element("add.share")).isHittable)
            try audit(only: "add.")
            reveal(addDeviceKind(.computer)).tap()
            XCTAssertTrue(reveal(element("add.share")).isHittable)
            try audit(only: "add.")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Add a device, \(appearance == .dark ? "dark" : "light")"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    /// The filled buttons' paper text keeps 4.5:1 on their ink in both appearances: Add a device
    /// before any device, and Done once one connects. Read from the pixels: the audit doesn't look
    /// at a button's own label.
    func testFilledButtonsKeepTheirContrastInBothAppearances() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            for (scenario, id) in [(Scenario.noDevices, "add.open"), (.addDeviceDone, "add.done")] {
                launch(scenario)
                let button = reveal(element(id))
                waitUntilStill(button)
                let ratio = textContrast(of: button)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(id) in \(appearance == .dark ? "dark" : "light") mode: \(ratio):1")
                app.terminate()
            }
        }
    }

    func testAddDeviceSheetPassesTheStructuralAudit() throws {
        launch(.noDevices)
        openAddDevice()
        reveal(element("add.step4"))
        try audit(types: structuralAudit)
    }

    func testWireGuardProblemSectionPassesTheAccessibilityAudit() throws {
        launch(.wireGuardNeedsReset)
        XCTAssertTrue(element("wireguard.reset").waitForExistence(timeout: 5))
        try audit()
    }

    func testQRCodeProblemPassesTheStructuralAudit() throws {
        launch(.qrCodeUnsaved)
        reveal(staticText("add.problem")) // the warning icon carries the identifier too
        try audit(types: structuralAudit)
    }

    /// A device that isn't connected says so in text that passes, in both appearances (#32). The
    /// other device test opens the iPad, which is connected.
    func testAnUnconnectedDeviceScreenPassesTheAccessibilityAudit() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.sharing)
            openDevice("Windows PC")
            XCTAssertEqual(staticText("device.status").label, Copy.notConnected)
            try audit()
            app.terminate()
        }
    }

    func testDeviceScreenPassesTheAccessibilityAudit() throws {
        launch(.sharing)
        openDevice("iPad")
        XCTAssertTrue(element("device.status").waitForExistence(timeout: 5))
        try audit()
    }

    func testADeviceProblemPassesTheAccessibilityAudit() throws {
        launch(.qrCodeUnsaved)
        openDevice("iPad")
        removeOpenDevice()
        XCTAssertTrue(staticText("device.problem").waitForExistence(timeout: 5))
        try audit()
    }

    /// The questions before something that can't be undone keep their text and both buttons at the
    /// largest text size, on the smallest iPhone.
    func testTheQuestionsAtTheLargestTextKeepTheirButtons() {
        launch(.sharing, arguments: largestText)
        reveal(element("device.iPad"), maxSwipes: 40).tap()
        reveal(element("device.remove"), maxSwipes: 40).tap()
        expectQuestion("Remove", "remove-question-largest")
        app.terminate()
        launch(.proxy, arguments: largestText)
        reveal(element("proxy.row"), maxSwipes: 40).tap()
        reveal(element("proxy.off"), maxSwipes: 40).tap()
        expectQuestion(Copy.turnOffProxyButton, "turn-off-question-largest")
        app.terminate()
        launch(.wireGuardNeedsReset, arguments: largestText)
        reveal(element("wireguard.reset"), maxSwipes: 40).tap()
        expectQuestion("Start Over", "start-over-question-largest")
    }

    private func expectQuestion(_ button: String, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), name, file: file, line: line)
        add(screenshot(name))
        XCTAssertTrue(alert.buttons[button].isHittable, button, file: file, line: line)
        XCTAssertTrue(alert.buttons["Cancel"].isHittable, "Cancel", file: file, line: line)
        cancelAlert(file: file, line: line)
        waitUntilGone(alert, file: file, line: line)
    }

    /// Ready's title is longer than "Sharing": at the largest text size it wraps and the card's way to
    /// stop is still reached, also in a language written without spaces.
    func testReadyAtTheLargestTextKeepsItsWords() {
        for (scenario, language) in [(Scenario.noDevices, "en"), (.noDevices, "ja"), (.disconnected, "ja"), (.disconnected, "zh-Hans")] {
            launch(scenario, arguments: largestText + ["-AppleLanguages", "(\(language))"])
            add(screenshot("home-\(scenario)-largest-\(language)"))
            XCTAssertLessThanOrEqual(element("status.title").frame.maxX, app.windows.firstMatch.frame.maxX, language)
            reveal(element("status.headline"), maxSwipes: 30)
            add(screenshot("home-\(scenario)-largest-\(language)-line"))
            XCTAssertTrue(reveal(element("status.stopHint"), maxSwipes: 60).exists, language)
            app.terminate()
        }
    }

    /// Remove, and Remove again in the alert.
    private func removeOpenDevice() {
        reveal(element("device.remove"), maxSwipes: 30).tap()
        app.alerts.buttons["Remove"].tap()
    }

    /// At a large text size a device's use wraps rather than being cut off, as "9.5 GB of 10 GB this…"
    /// was on a connected device's row (#405). The system's clipped-text audit doesn't see it.
    func testLargeTextKeepsADevicesUseWhole() {
        launch(.limits, arguments: accessibilityXL)
        let font = UIFont.preferredFont(forTextStyle: .subheadline,
                                        compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge))
        for (name, used) in [("iPad", "9.5 GB of 10 GB this month"), ("Pixel", "1.5 GB of 1 GB this month")] {
            let row = reveal(element("device.\(name)"), maxSwipes: 30)
            let text = row.staticTexts[used]
            let needs = (used as NSString).size(withAttributes: [.font: font]).width
            if needs > text.frame.width + 1 {
                XCTAssertGreaterThan(text.frame.height, 1.5 * font.lineHeight, "\(name)'s use is cut to one line: \(text.frame), needs \(needs)")
            }
        }
    }

    /// The chart of a device's days (#348) in both appearances, and at the largest text size, where its
    /// words go under one another and stay inside the card.
    func testTheDaysChartPassesTheAuditAndFitsAtTheLargestTextSize() throws {
        for (name, appearance, arguments) in [("light", XCUIDevice.Appearance.light, []), ("dark", .dark, []), ("largest text", .light, largestText)] {
            XCUIDevice.shared.appearance = appearance
            launch(.sharing, arguments: arguments)
            reveal(element("device.iPad"), maxSwipes: 30).tap()
            XCTAssertTrue(app.navigationBars["iPad"].waitForExistence(timeout: 5), name)
            let chart = reveal(element("device.days"), maxSwipes: 30)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Data per day, \(name)"
            shot.lifetime = .keepAlways
            add(shot)
            XCTAssertLessThanOrEqual(chart.frame.maxX, app.windows.firstMatch.frame.maxX - trailingInset, name)
            try audit(only: "device.days")
            app.terminate()
        }
    }

    func testLargeTextGrowsTheDeviceRows() {
        launch(.sharing)
        let normal = reveal(element("device.iPad")).frame.height
        app.terminate()
        launch(.sharing, arguments: accessibilityXL)
        XCTAssertGreaterThan(reveal(element("device.iPad"), maxSwipes: 30).frame.height, normal * 1.3)
    }

    func testLargeTextKeepsTheQRSectionAndDeviceRowsReachable() {
        assertQRSectionAndDeviceRowsReachable(textSize: accessibilityXL)
    }

    func testLargestTextKeepsTheQRSectionAndDeviceRowsReachable() {
        assertQRSectionAndDeviceRowsReachable(textSize: largestText)
    }

    private func assertQRSectionAndDeviceRowsReachable(textSize: [String]) {
        launch(.sharing, arguments: textSize)
        XCTAssertTrue(reveal(element("device.iPad"), maxSwipes: 30).isHittable)
        XCTAssertTrue(reveal(element("device.Windows PC"), maxSwipes: 30).isHittable)
        openAddDevice(maxSwipes: 30)
        XCTAssertTrue(reveal(element("add.qr"), maxSwipes: 30).isHittable)
        XCTAssertTrue(reveal(element("add.step4"), maxSwipes: 30).exists)
        reveal(element("add.kind.computer"), maxSwipes: 30).tap()
        XCTAssertTrue(reveal(element("add.address"), maxSwipes: 30).isHittable)
        XCTAssertTrue(reveal(element("add.share"), maxSwipes: 30).isHittable)
    }

    func testLargeTextKeepsTheProblemAndResetReachable() {
        launch(.wireGuardNeedsReset, arguments: accessibilityXL)
        let banner = staticText("wireguard.problem")
        XCTAssertTrue(reveal(banner, maxSwipes: 30).exists)
        XCTAssertGreaterThan(banner.frame.height, 40, "the banner wraps instead of shrinking")
        XCTAssertTrue(reveal(element("wireguard.reset"), maxSwipes: 30).isHittable)
    }

    func testLargeTextKeepsADeviceProblemReadable() {
        launch(.qrCodeUnsaved, arguments: accessibilityXL)
        reveal(element("device.Windows PC"), maxSwipes: 30).tap()
        XCTAssertTrue(app.navigationBars["Windows PC"].waitForExistence(timeout: 5))
        removeOpenDevice()
        let problem = staticText("device.problem")
        XCTAssertTrue(problem.waitForExistence(timeout: 5))
        XCTAssertTrue(reveal(problem, maxSwipes: 30).exists)
        XCTAssertGreaterThan(problem.frame.height, 40, "the message wraps instead of shrinking")
    }

    func testLargeTextKeepsTheDeviceScreenReachable() {
        launch(.sharing, arguments: accessibilityXL)
        reveal(element("device.iPad"), maxSwipes: 30).tap()
        XCTAssertTrue(element("device.status").waitForExistence(timeout: 5))
        XCTAssertTrue(reveal(element("device.remove"), maxSwipes: 30).isHittable)
    }

    func testDarkModeProblemSection() throws {
        XCUIDevice.shared.appearance = .dark
        launch(.wireGuardNeedsReset)
        XCTAssertTrue(element("wireguard.problem").waitForExistence(timeout: 5))
        try audit()
    }

    func testDarkModeDeviceScreen() throws {
        XCUIDevice.shared.appearance = .dark
        launch(.sharing)
        openDevice("iPad")
        try audit()
    }

    /// The old-address warning under a device's row on Home, now secondary text with an ink
    /// triangle (#412), keeps its contrast in both appearances.
    func testTheOldAddressWarningOnARowPassesTheAudit() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.oldAddress)
            reveal(element("device.Windows PC"))
            try audit()
            app.terminate()
        }
    }

    func testDarkModeWaitingScreen() {
        XCUIDevice.shared.appearance = .dark
        launch(.waiting)
        XCTAssertEqual(label(of: "status.title"), Copy.waitingForDevice)
    }
}

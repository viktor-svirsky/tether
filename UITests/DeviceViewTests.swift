import XCTest

/// One device's screen (status, rename, remove) and the WireGuard problem section on the main screen.
final class DeviceViewTests: TetherUITestCase {
    // The status card's line under the problem's title (M9).
    private let lockedText = "iOS opens them after the first unlock since a restart. Tether tries again by itself. If this stays for a minute, restart the iPhone."
    private let resetText = "Start over with new keys. Every device has to be added again."
    private let unsavedText = "It tries again by itself. If this stays, share the log in a GitHub issue."

    // MARK: one device

    func testTappingADeviceOpensItsScreenWithStatusAndRemove() {
        launch(.sharing)
        openDevice("iPad")
        XCTAssertEqual(staticText("device.status").label, "Connected")
        // Below the screen on an iPhone SE.
        XCTAssertTrue(reveal(element("device.remove")).exists)
        assertNowhere(element("wireguard.qr"), text(containing: "10.7.0.2"), message: "no per-device code or address any more")
        assertNowhere(element("device.lastConnected"), message: "connected says it")
        // Where its handshake comes from, without the port (#73).
        XCTAssertEqual(reveal(staticText("device.connectsFrom")).label, "Connects from 172.20.10.2")
    }

    /// A connected device's own speed over the last 30 seconds, the main screen's graph (#382). The
    /// demo's iPad carries all of the demo's traffic, so its speeds and peak are the main screen's.
    func testAConnectedDeviceShowsItsOwnSpeedGraph() {
        launch(.sharing)
        let homeSpeed = reveal(element("traffic.download")).frame.height
        let homeGraph = element("traffic.history").frame.height
        openDevice("iPad")
        XCTAssertEqual(reveal(element("device.speedHistory.download")).label, "Download 3.2 Mbit/s")
        XCTAssertEqual(element("device.speedHistory.upload").label, "Upload 400 kbit/s")
        let graph = reveal(element("device.speedHistory"))
        // The main screen's card, not a smaller line, and the graph with its peak and "30 s" under it (#402).
        XCTAssertEqual(element("device.speedHistory.download").frame.height, homeSpeed, accuracy: 1)
        XCTAssertEqual(graph.frame.height, homeGraph, accuracy: 1)
        XCTAssertEqual(graph.label, "Speed history, last 30 seconds")
        XCTAssertEqual(graph.value as? String, "Peak download 3.2 Mbit/s, peak upload 400 kbit/s")
        // Closing the screen empties it, and a demo has no sampler to read it again.
        goBack(to: "Tether")
        openDevice("iPad")
        XCTAssertEqual(reveal(element("device.speedHistory")).value as? String, "Waiting for traffic samples")
        XCTAssertEqual(reveal(element("device.speedHistory.download")).label, "Download 0 bit/s")
    }

    /// What a device used this month and last, through Tether (#75), with down and up under it (#73).
    /// The demo's iPad used 3.12 GB of its 10 GB limit, and the Windows PC has no limit and used nothing.
    func testADeviceShowsItsDataThisMonthAndLast() throws {
        launch(.sharing)
        openDevice("iPad")
        let thisMonth = reveal(element("device.thisMonth"))
        XCTAssertTrue(thisMonth.label.contains("3.12 GB of 10 GB this month") && thisMonth.label.contains("Resets on November 1"), thisMonth.label)
        XCTAssertTrue(thisMonth.label.contains("3 GB down, 120 MB up"), "read as words, not arrows: \(thisMonth.label)")
        let lastMonth = reveal(element("device.lastMonth"))
        XCTAssertTrue(lastMonth.label.contains("Last month") && lastMonth.label.contains("0 bytes"), lastMonth.label)
        XCTAssertTrue(sectionHeader("Data through Tether").exists)
        // The card says when it resets, so the footer doesn't say it again (L7).
        XCTAssertEqual(reveal(element("device.limitFooter")).label,
                       "Counts data both ways. When iPad reaches it, Tether pauses iPad until the count resets. You can resume it sooner.")
        try audit(only: "device.")
        goBack(to: "Tether")
        openDevice("Windows PC")
        XCTAssertEqual(reveal(element("device.thisMonth")).label, "Not used this month", "no limit, no meter, no 0 bytes")
        XCTAssertEqual(reveal(element("device.limitFooter")).label,
                       "Counts data both ways. With a limit, Tether pauses Windows PC when it reaches it, until the count resets on November 1.")
    }

    /// What it used each day (#348): today at first, then the day a tap or VoiceOver's swipe picks. The
    /// demo's iPad used 3.12 GB from October 1 to its October 17, 620 MB of it today.
    func testADeviceShowsItsDataPerDay() throws {
        launch(.sharing)
        openDevice("iPad")
        let chart = reveal(element("device.days"))
        XCTAssertTrue(sectionHeader("Data per day").exists)
        XCTAssertEqual(chart.label, "Data per day, last 31 days")
        XCTAssertEqual(value(of: chart), "Today, 620 MB, 600 MB down, 20 MB up")
        try audit(only: "device.")
        // Halfway down the bars, in the middle of the 31 days, then among those before the demo's first. From the
        // middle, as the element's frame runs past the card's edges.
        chart.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        XCTAssertEqual(value(of: chart), "October 2, 186 MB, 180 MB down, 6 MB up")
        chart.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6)).tap()
        XCTAssertTrue(value(of: chart).hasPrefix("September ") && value(of: chart).hasSuffix(", nothing used"), value(of: chart))
    }

    /// A device that used nothing yet says so in place of the chart, and a history that can't be read
    /// isn't shown as none (#348).
    func testADeviceWithNoDaysSaysWhy() throws {
        launch(.sharing)
        openDevice("Windows PC")
        XCTAssertEqual(reveal(element("device.days.empty")).label, "No days yet. Each day it uses Tether from now on shows here.")
        app.terminate()
        launch(.historyUnreadable)
        openDevice("iPad")
        XCTAssertEqual(reveal(staticText("device.days.problem")).label, "Tether can't read the days it saved right now. It tries again by itself.")
        try audit(only: "device.")
        assertNowhere(element("device.days"), element("device.days.empty"), message: "not known, which isn't none")
    }

    /// The Data limit is a menu: None, 5, 10, 20, 50 GB and Other amount, which asks for GB.
    func testTheLimitIsAMenuWithOtherAmount() {
        launch(.sharing)
        openDevice("Windows PC")
        let menu = reveal(app.buttons["device.limit"].firstMatch)
        XCTAssertTrue(menu.label.contains(Copy.dataLimit) && (menu.label.contains("None") || value(of: menu) == "None"), menu.label)
        menu.tap()
        for choice in ["None", "5 GB", "10 GB", "20 GB", "50 GB", "Other amount"] {
            XCTAssertTrue(app.buttons[choice].waitForExistence(timeout: 3), choice)
        }
        app.buttons["Other amount"].tap()
        // A SwiftUI alert doesn't pass its text field's identifier on, so it's found in the alert.
        let alert = app.alerts["Data limit"]
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        let amount = alert.textFields.firstMatch
        amount.tap()
        amount.typeText("7.5")
        alert.buttons["Set"].tap()
        let meter = reveal(element("device.thisMonth"))
        XCTAssertTrue(meter.label.contains("0 bytes of 7.5 GB this month"), meter.label)
        XCTAssertTrue(reveal(app.buttons["device.limit"].firstMatch).label.contains("7.5 GB") || value(of: app.buttons["device.limit"].firstMatch) == "7.5 GB")
    }

    /// And when it last connected (#73): two hours before the demo's 6 PM. What to do on that device
    /// is under it (M1).
    func testAnUnconnectedDeviceSaysNotConnected() {
        launch(.sharing)
        openDevice("Windows PC")
        XCTAssertEqual(staticText("device.status").label, Copy.notConnected)
        XCTAssertEqual(staticText("device.notConnectedHint").label, Copy.notConnectedHint)
        let last = reveal(element("device.lastConnected")).label
        XCTAssertTrue(last.contains("Last connected") && last.contains("Today at 4:00"), last)
        assertNowhere(element("device.connectsFrom"), element("device.speedHistory"), message: "only while connected")
    }

    /// Its link to this iPhone (#378), measured when the screen shows: the demo's iPad answered 20 of
    /// 20 pings at 4 ms a minute before the demo's 6 PM, with its last handshake 30 s before it. A
    /// device that isn't connected has no such section.
    func testAConnectedDeviceShowsItsLinkToThisIPhone() throws {
        launch(.sharing)
        openDevice("iPad")
        let ping = reveal(element("device.link.ping")).label
        // Audited with the link section in view, not at the end of the screen: there, with the speed graph's row
        // scrolled away above, the audit on iOS 27.1 never finished, every run (#391). Without the graph it did.
        try audit(only: "device.")
        XCTAssertTrue(sectionHeader("Link to this iPhone").exists)
        XCTAssertTrue(ping.contains("Ping") && ping.contains("4 ms"), ping)
        XCTAssertTrue(reveal(element("device.link.jitter")).label.contains("1 ms"))
        XCTAssertTrue(reveal(element("device.link.lost")).label.contains("0 of 20"))
        let handshake = reveal(element("device.lastHandshake")).label
        XCTAssertTrue(handshake.contains("Last handshake") && handshake.contains("Just now"), handshake)
        let footer = reveal(element("device.linkFooter")).label
        XCTAssertTrue(footer.hasPrefix("20 pings over the hotspot at") && footer.contains("5:59"), footer)
        XCTAssertTrue(reveal(app.buttons["device.measureLink"].firstMatch).exists)
        goBack(to: "Tether")
        openDevice("Windows PC")
        assertNowhere(element("device.link.ping"), element("device.lastHandshake"), message: "not connected: no link section")
    }

    /// A device that answers no ping says No reply, and that some devices don't answer pings (#378).
    func testADeviceThatDoesntAnswerPingsSaysNoReply() {
        launch(.linkNoReply)
        openDevice("iPad")
        XCTAssertTrue(reveal(element("device.link.ping")).label.contains("No reply"))
        assertNowhere(element("device.link.jitter"), element("device.link.lost"), message: "nothing to say with no reply")
        let footer = reveal(element("device.linkFooter")).label
        XCTAssertTrue(footer.hasPrefix("iPad didn't answer 20 pings at") && footer.contains("Some devices don't answer pings"), footer)
    }

    /// Without a limit, this month is a big number with down and up under it (#73).
    func testWithoutALimitThisMonthIsABigNumberWithDownAndUp() {
        launch(.sharing)
        openDevice("iPad")
        reveal(app.buttons["device.limit"].firstMatch).tap()
        XCTAssertTrue(app.buttons["None"].waitForExistence(timeout: 3))
        app.buttons["None"].tap()
        let thisMonth = reveal(element("device.thisMonth")).label
        XCTAssertTrue(thisMonth.contains("3.12 GB") && thisMonth.contains("this month") && thisMonth.contains("3 GB down, 120 MB up"), thisMonth)
        assertNowhere(text(containing: "of 10 GB"), text(containing: "Resets on"), message: "no meter without a limit")
    }

    /// A paused device says why it can't connect, not when it last did or from where (#73).
    func testAPausedDeviceDoesntSayWhenItLastConnected() {
        launch(.paused)
        openDevice("iPad")
        XCTAssertEqual(staticText("device.status").label, "Paused")
        assertNowhere(element("device.lastConnected"), element("device.notConnectedHint"))
        assertNowhere(element("device.connectsFrom"), element("device.speedHistory"), message: "its tunnel is up, but it isn't connected")
    }

    func testBackReturnsToTheMainScreen() {
        launch(.sharing)
        openDevice("iPad")
        goBack(to: "Tether")
        waitUntilHittable(element("status.title"))
        XCTAssertTrue(element("device.iPad").waitForExistence(timeout: 5))
    }

    /// On the device's screen, through the title: tapping it opens a menu with Rename.
    private func rename(_ name: String, to newName: String) {
        app.navigationBars[name].buttons[name].tap()
        app.buttons["Rename"].firstMatch.tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // The field usually starts editing by itself. A tap on it then opens the edit menu, and on iOS 26.5
        // the keys typed under it land 6 to 24 seconds later, so it taps only when no keyboard is up within 2 s.
        if !app.keyboards.firstMatch.waitForExistence(timeout: 2) { field.tap() }
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: name.count) + newName + "\n")
        // Even then they can land over 7 seconds later there. The last one, return, closes the field.
        waitUntilGone(field, timeout: 30)
    }

    func testRenamingADeviceChangesItsRow() {
        launch(.sharing)
        openDevice("Windows PC")
        rename("Windows PC", to: "Work PC")
        XCTAssertTrue(app.navigationBars["Work PC"].waitForExistence(timeout: 5))
        assertNowhere(element("device.problem"))
        goBack(to: "Tether")
        XCTAssertTrue(reveal(element("device.Work PC")).exists)
        assertNowhere(element("device.Windows PC"))
    }

    /// A Rename row, since the title's menu is easy to miss (#173), next to Remove under the data, so
    /// Pause comes right after the status (L6). The name is selected, so typing replaces it.
    func testTheRenameRowRenamesTheDevice() {
        launch(.sharing)
        openDevice("Windows PC")
        let row = reveal(element("device.rename"))
        XCTAssertEqual(row.label, "Rename")
        // Frames read in one scroll position: a List drops rows far off screen, so each is checked
        // only while it's there.
        let remove = reveal(element("device.remove"))
        // The two rows touch: Rename ends where Remove starts.
        XCTAssertLessThanOrEqual(row.frame.maxY, remove.frame.minY, "above Remove")
        let limit = app.buttons["device.limit"].firstMatch
        if limit.exists { XCTAssertGreaterThan(row.frame.minY, limit.frame.maxY, "under the data") }
        let pause = element("device.pause")
        if pause.exists, limit.exists { XCTAssertLessThan(pause.frame.maxY, limit.frame.minY, "Pause above the data") }
        row.tap()
        let alert = app.alerts["Rename"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let field = alert.textFields.firstMatch
        XCTAssertEqual(field.value as? String, "Windows PC")
        waitUntilStill(field)
        field.typeText("Work PC")
        alert.buttons["Save"].tap()
        XCTAssertTrue(app.navigationBars["Work PC"].waitForExistence(timeout: 5))
        assertNowhere(element("device.problem"))
        goBack(to: "Tether")
        XCTAssertTrue(reveal(element("device.Work PC")).exists)
        assertNowhere(element("device.Windows PC"))
    }

    func testCancellingRenameKeepsTheName() {
        launch(.sharing)
        openDevice("iPad")
        reveal(element("device.rename")).tap()
        let alert = app.alerts["Rename"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.textFields.firstMatch.typeText("Other")
        alert.buttons["Cancel"].tap()
        waitUntilGone(alert)
        XCTAssertTrue(app.navigationBars["iPad"].exists)
    }

    func testCancellingTheRemoveDialogKeepsTheDevice() {
        launch(.sharing)
        openDevice("iPad")
        reveal(element("device.remove")).tap()
        let alert = app.alerts["Remove iPad?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["After that it can't connect. Delete its tunnel in its WireGuard app too."].exists, "what it costs, in the question")
        cancelAlert()
        waitUntilGone(alert)
        XCTAssertTrue(app.navigationBars["iPad"].exists, "still on the device's screen")
        goBack(to: "Tether")
        XCTAssertTrue(reveal(element("device.iPad")).exists)
        XCTAssertTrue(element("device.Windows PC").exists)
    }

    func testRemovingADeviceTakesItOffTheListAndKeepsTheOther() {
        launch(.sharing)
        openDevice("Windows PC")
        reveal(element("device.remove")).tap()
        app.alerts.buttons["Remove"].tap()
        XCTAssertTrue(element("status.title").waitForExistence(timeout: 5), "back on the main screen")
        waitUntilGone(element("device.Windows PC"))
        XCTAssertTrue(reveal(element("device.iPad")).exists)
        assertNowhere(element("device.Windows PC"))
    }

    /// On an IPv6-only carrier the iPhone's address changes with the cellular session, and a device set
    /// up before points at the old one (#65). Its row and its screen say so, and only its own, and its
    /// screen gives it a new config (M1).
    func testADeviceWhoseConfigPointsAtAnOldAddressSaysToGiveItANewConfig() {
        launch(.oldAddress)
        let pc = reveal(element("device.Windows PC"))
        XCTAssertTrue(pc.label.contains("Its config points at an old address. Give it a new config."), pc.label)
        XCTAssertFalse(element("device.iPad").label.contains("old address"), element("device.iPad").label)
        openDevice("Windows PC")
        let warning = staticText("device.oldAddress")
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertEqual(warning.label, "Its config points at an old address of this iPhone, so it can't connect.")
        XCTAssertEqual(reveal(element("device.newConfig")).label, Copy.giveNewConfig)
        assertNowhere(element("device.notConnectedHint"), message: "the warning says what to do")
        XCTAssertTrue(reveal(element("device.remove")).exists) // below the screen on an iPhone SE
        goBack(to: "Tether")
        openDevice("iPad")
        assertNowhere(element("device.oldAddress"), element("device.newConfig"))
    }

    /// Give it a new config opens Add a device for this device, on its WireGuard steps. Closing it
    /// leaves the device as it was.
    func testGiveItANewConfigOpensAddADeviceForIt() {
        launch(.oldAddress)
        openDevice("Windows PC")
        reveal(element("device.newConfig")).tap()
        XCTAssertTrue(app.navigationBars["New config for Windows PC"].waitForExistence(timeout: 5), "Add a device did not open for it")
        XCTAssertTrue(element("add.step1").exists)
        element("add.close").tap()
        waitUntilGone(element("add.close"))
        XCTAssertTrue(app.navigationBars["Windows PC"].exists, "back on its screen")
        XCTAssertTrue(staticText("device.oldAddress").exists, "nothing changed")
    }

    /// A device whose config uses this iPhone's name, while the name isn't answered (taken by another
    /// device, say), says that, not that its address is old (#65).
    func testADeviceOnANameThatIsntAnsweredSaysSo() {
        launch(.nameNotAnswered)
        let pc = reveal(element("device.Windows PC"))
        XCTAssertTrue(pc.label.contains("Its config uses this iPhone's name, which isn't answering. Give it a new config."), pc.label)
        XCTAssertFalse(pc.label.contains("old address"), pc.label)
        openDevice("Windows PC")
        let warning = staticText("device.oldAddress")
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        XCTAssertEqual(warning.label, "Its config uses this iPhone's name, which isn't answering on the hotspot, so it can't connect.")
        XCTAssertTrue(reveal(element("device.newConfig")).exists)
    }

    /// A usual carrier's address never changes, so nothing says it did.
    func testNoDevicePointsAtAnOldAddressOnAUsualCarrier() {
        launch(.sharing)
        reveal(element("device.Windows PC"))
        assertNowhere(text(containing: "old address"))
        openDevice("Windows PC")
        assertNowhere(element("device.oldAddress"))
    }

    // MARK: a limit that pauses it at once (L1)

    /// Picks a limit from the Data limit menu.
    private func pickLimit(_ choice: String) {
        reveal(app.buttons["device.limit"].firstMatch).tap()
        XCTAssertTrue(app.buttons[choice].waitForExistence(timeout: 3), choice)
        app.buttons[choice].tap()
    }

    /// The demo's iPad used 9.5 GB of its 10 GB. 5 GB would pause it at once, so it asks first, and
    /// Cancel keeps the 10 GB.
    func testALimitUnderWhatItUsedAsksFirst() {
        launch(.limits)
        openDevice("iPad")
        pickLimit("5 GB")
        let alert = app.alerts["iPad already used 9.5 GB"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["With a 5 GB limit it pauses now, until the count resets on November 1."].exists)
        alert.buttons["Cancel"].tap()
        waitUntilGone(alert)
        XCTAssertTrue(reveal(element("device.thisMonth")).label.contains("of 10 GB"), "the limit stays")
        // At the top of the screen, which a small one like the iPhone Duo's scrolled away for the limit.
        XCTAssertEqual(reveal(staticText("device.status")).label, "Connected")
        pickLimit("5 GB")
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Set the limit and pause it"].tap()
        let status = reveal(staticText("device.status"))
        let paused = expectation(for: NSPredicate(format: "label == 'Paused at its limit'"), evaluatedWith: status)
        XCTAssertEqual(XCTWaiter().wait(for: [paused], timeout: 10), .completed, status.label)
        XCTAssertTrue(reveal(element("device.thisMonth")).label.contains("of 5 GB"))
    }

    /// A typed amount asks the same, and one over what it used doesn't ask.
    func testATypedLimitUnderWhatItUsedAsksToo() {
        launch(.limits)
        openDevice("iPad")
        pickLimit("Other amount")
        let typing = app.alerts["Data limit"]
        XCTAssertTrue(typing.waitForExistence(timeout: 3))
        let amount = typing.textFields.firstMatch
        amount.tap()
        amount.typeText("1")
        typing.buttons["Set"].tap()
        let alert = app.alerts["iPad already used 9.5 GB"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["With a 1 GB limit it pauses now, until the count resets on November 1."].exists)
        alert.buttons["Cancel"].tap()
        waitUntilGone(alert)
        pickLimit("20 GB")
        XCTAssertTrue(reveal(element("device.thisMonth")).label.contains("of 20 GB"), "set at once")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    // MARK: problems

    func testARenameThatCantBeSavedSaysSoAndKeepsTheName() {
        launch(.qrCodeUnsaved)
        openDevice("Windows PC")
        rename("Windows PC", to: "Work PC")
        let problem = staticText("device.problem")
        XCTAssertTrue(problem.waitForExistence(timeout: 5))
        XCTAssertEqual(problem.label, "The new name couldn't be saved.")
        // The title shows the saved name. The bar's identifier keeps what was typed, so the test reads the title itself.
        XCTAssertTrue(app.navigationBars.buttons["Windows PC"].waitForExistence(timeout: 5), "the old name stays")
        XCTAssertFalse(app.navigationBars.buttons["Work PC"].exists)
        goBack(to: "Tether")
        XCTAssertTrue(reveal(element("device.Windows PC")).exists)
        openDevice("iPad")
        assertNowhere(element("device.problem"), message: "it belongs to the Windows PC")
    }

    func testARemovalThatCantBeSavedStaysOnTheDeviceAndSaysSo() {
        launch(.qrCodeUnsaved)
        openDevice("Windows PC")
        reveal(element("device.remove")).tap()
        app.alerts.buttons["Remove"].tap()
        let problem = staticText("device.problem")
        XCTAssertTrue(problem.waitForExistence(timeout: 5))
        XCTAssertEqual(problem.label, "The device couldn't be removed.")
        XCTAssertTrue(app.navigationBars["Windows PC"].exists, "still on the device's screen")
        goBack(to: "Tether")
        XCTAssertTrue(reveal(element("device.Windows PC")).exists)
    }

    func testLockedKeysShowTheProblemAndNoQRCode() {
        launch(.wireGuardLocked)
        let banner = staticText("wireguard.problem")
        XCTAssertTrue(reveal(banner).exists)
        XCTAssertEqual(banner.label, lockedText)
        XCTAssertEqual(label(of: "status.title"), "Tether can't read its keys yet")
        assertNowhere(element("wireguard.reset"), message: "a locked Keychain gets better by unlocking, not by starting over")
        assertNowhere(element("add.open"))
    }

    /// A code for keys that aren't saved could never connect, since the next launch makes new ones.
    func testNewKeysThatCantBeSavedSaySoAndShowNoQRCode() {
        launch(.wireGuardUnsaved)
        let banner = staticText("wireguard.problem")
        XCTAssertTrue(reveal(banner).exists)
        XCTAssertEqual(banner.label, unsavedText)
        XCTAssertEqual(label(of: "status.title"), "Tether can't save its keys")
        assertNowhere(element("add.open"), element("add.problem"), element("wireguard.reset"))
    }

    /// Without the hotspot there's no QR code either, so a new user would have no way to add a device and no reason why.
    /// The problem takes the card's title, ahead of waiting (`HomeStatus`).
    func testLockedKeysShowBeforeTheHotspotIsOn() {
        launch(.wireGuardLockedWaiting)
        XCTAssertEqual(label(of: "status.title"), "Tether can't read its keys yet")
        let banner = staticText("wireguard.problem")
        XCTAssertTrue(reveal(banner).exists)
        XCTAssertEqual(banner.label, lockedText)
        assertNowhere(element("add.open"), element("wireguard.reset"))
    }

    func testUnreadableKeysOfferToStartOver() {
        launch(.wireGuardNeedsReset)
        XCTAssertEqual(staticText("wireguard.problem").label, resetText)
        XCTAssertEqual(reveal(element("wireguard.reset")).label, "Start over with new keys")
        assertNowhere(element("add.open"))
    }

    /// It removes every device, so it asks first and says what it costs (#174).
    func testStartingOverAsksFirst() {
        launch(.wireGuardNeedsReset)
        reveal(element("wireguard.reset")).tap()
        XCTAssertTrue(app.alerts.staticTexts["Every device has to be added again. If you went back to an older Tether, update it instead."].waitForExistence(timeout: 5))
        // Cancelling keeps the keys: the problem and the way out are still there.
        cancelAlert()
        XCTAssertEqual(staticText("wireguard.problem").label, resetText)
    }

    func testStartingOverClearsTheProblemAndShowsTheQRCode() {
        launch(.wireGuardNeedsReset)
        reveal(element("wireguard.reset")).tap()
        app.alerts.buttons["Start Over"].tap()
        waitUntilGone(element("wireguard.problem"))
        assertNowhere(element("wireguard.reset"))
        XCTAssertEqual(reveal(element("add.open")).label, "Add a device", "no device yet after starting over")
    }
}

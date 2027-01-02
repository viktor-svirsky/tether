import XCTest

/// The card at the top of the main screen: is the phone sharing, and is anyone using it.
final class StatusCardTests: TetherUITestCase {
    func testWaitingExplainsTheHotspotMayBeOffOrEmpty() {
        launch(.waiting)
        XCTAssertEqual(label(of: "status.title"), Copy.waitingForDevice)
        XCTAssertEqual(label(of: "status.hotspotHint"), "Turn on Personal Hotspot, then join it from the other device. Tether starts when the first device joins.")
        XCTAssertEqual(label(of: "status.hotspotPath"), Copy.hotspotPath)
        // Tether sleeps 10 minutes after it's left, which nothing said (H2).
        XCTAssertEqual(reveal(element("status.sleepHint")).label,
                       "Open Tether before you turn the hotspot on. It waits 10 minutes after you leave it, then sleeps. To wake it without opening it, see Settings > Help.")
        assertNowhere(element("status.headline"))
    }

    func testWaitingHidesTheSharingSections() {
        launch(.waiting)
        assertNowhere(element("traffic.speeds"), element("traffic.history"), sectionHeader("DEVICES"), element("carrier.ping"))
        XCTAssertTrue(reveal(element("add.open")).exists, "it leads with adding a device")
    }

    func testSharingShowsSpeedHistoryForBothDirections() {
        launch(.sharing)
        let history = element("traffic.history")
        XCTAssertTrue(history.exists)
        XCTAssertEqual(history.label, "Speed history, last 30 seconds")
        XCTAssertEqual(history.value as? String, "Peak download 3.2 Mbit/s, peak upload 400 kbit/s")
    }

    private let hotspotAlone = "Joining the hotspot alone doesn't use Tether. Connect with WireGuard or set up the proxy."

    /// The hotspot is on and nothing is added: not Sharing, since a device on the hotspot alone goes
    /// around Tether. The carrier and the way to stop stay.
    func testNoDevicesSaysNobodyUsesTetherYet() {
        launch(.noDevices)
        XCTAssertEqual(label(of: "status.title"), Copy.noDeviceYet)
        XCTAssertEqual(label(of: "status.headline"), hotspotAlone)
        assertNowhere(element("traffic.speeds"), element("traffic.history"))
        XCTAssertTrue(reveal(element("carrier.ping")).exists)
        XCTAssertEqual(reveal(element("status.stopHint")).label, Copy.stopHint)
    }

    func testADisconnectedDeviceSaysNoneIsConnected() throws {
        launch(.disconnected)
        XCTAssertEqual(label(of: "status.title"), Copy.noDeviceConnected)
        XCTAssertEqual(label(of: "status.headline"), hotspotAlone)
        add(screenshot("home-disconnected"))
        try audit()
        assertNowhere(element("traffic.speeds"), element("traffic.history"))
        XCTAssertTrue(reveal(element("device.iPad")).exists)
        XCTAssertEqual(reveal(element("status.stopHint")).label, Copy.stopHint)
    }

    /// Over Wi-Fi there's no hotspot to join, so nothing is said of one.
    func testOverWiFiWithNoDeviceConnected() {
        launch(.wifiDisconnected)
        XCTAssertEqual(label(of: "status.title"), Copy.noDeviceConnected)
        XCTAssertEqual(label(of: "status.headline"), "Over Wi-Fi")
        add(screenshot("home-wifi"))
        XCTAssertEqual(label(of: "wifi.address"), "This iPhone's address")
        XCTAssertTrue(reveal(element("wifi.stop")).exists)
        assertNowhere(element("traffic.speeds"), element("status.stopHint"), element("carrier.ping"), text(containing: "Joining the hotspot"))
    }

    /// The proxy alone is Sharing.
    func testOnlyTheProxyInUseIsSharing() {
        launch(.proxyOnly)
        XCTAssertEqual(label(of: "status.title"), "Sharing")
        XCTAssertEqual(label(of: "status.headline"), "The proxy is in use")
        add(screenshot("home-proxy-only"))
        XCTAssertTrue(element("traffic.speeds").exists)
    }

    /// For screenshots of Home with nothing added, and its audit with the longer title.
    func testReadyPassesTheAccessibilityAudit() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.noDevices)
            add(screenshot("home-nothing-added-\(appearance == .dark ? "dark" : "light")"))
            try audit()
            app.terminate()
        }
    }

    /// The hotspot is on but WireGuard can't start (keys locked after a restart), so nothing is shared.
    /// The reason is the title, one line says what to do, and nothing repeats it under the card (M9).
    func testLockedKeysDontSaySharing() {
        launch(.wireGuardLocked)
        XCTAssertEqual(label(of: "status.title"), "Tether can't read its keys yet")
        XCTAssertEqual(label(of: "wireguard.problem"),
                       "iOS opens them after the first unlock since a restart. Tether tries again by itself. If this stays for a minute, restart the iPhone.")
        assertNowhere(element("status.stopHint"), element("status.hotspotPath"), element("status.hotspotHint"), message: "a device has joined the hotspot")
        assertNowhere(element("wireguard.reset"), element("wireguard.shareLog"), message: "unlocking fixes it, not a button")
        assertNowhere(text(containing: "WireGuard isn't running"), text(containing: "can't share yet"))
    }

    /// The saved keys can't be read: the way out is the card's one button, after the same question as before.
    func testUnreadableKeysOfferToStartOver() {
        launch(.wireGuardNeedsReset)
        XCTAssertEqual(label(of: "status.title"), "Tether can't read its saved keys")
        XCTAssertEqual(label(of: "wireguard.problem"), "Start over with new keys. Every device has to be added again.")
        reveal(element("wireguard.reset")).tap()
        XCTAssertTrue(app.alerts.buttons["Start Over"].waitForExistence(timeout: 5), "it asks first")
        cancelAlert()
        assertNowhere(element("wireguard.shareLog"))
    }

    /// New keys can't be saved: share the log, with where to send it under the button.
    func testUnsavedKeysOfferTheLog() {
        launch(.wireGuardUnsaved)
        XCTAssertEqual(label(of: "status.title"), "Tether can't save its keys")
        XCTAssertEqual(label(of: "wireguard.problem"), "It tries again by itself. If this stays, share the log in a GitHub issue.")
        XCTAssertEqual(reveal(element("wireguard.shareLog")).label, "Share the log")
        XCTAssertEqual(reveal(element("wireguard.issues")).label, Copy.issuesLinkLabel)
        assertNowhere(element("wireguard.reset"))
    }

    /// Only share through a VPN is on and no VPN is: the card says the devices are kept out, not
    /// Sharing, with what to do and the way to the switch (H1).
    func testNoVPNKeepsTheDevicesOut() {
        launch(.vpnBlocked)
        XCTAssertEqual(label(of: "status.title"), Copy.keptOut)
        XCTAssertEqual(label(of: "status.headline"), "No VPN is on")
        XCTAssertEqual(label(of: "vpn.blocked"),
                       "No device gets through until a VPN is on. Turn your VPN on, or turn off Only share through a VPN in Settings.")
        assertNowhere(element("traffic.speeds"), element("traffic.history"), message: "nothing gets through, so no speeds")
        let ipad = reveal(element("device.iPad"))
        XCTAssertTrue(ipad.label.contains("Kept out, no VPN"), ipad.label)
        XCTAssertEqual(reveal(element("status.stopHint")).label, Copy.stopHint, "it still shares")
        reveal(element("status.openSettings")).tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "the link did not open Settings")
    }

    /// A stop leaves a note until Got it (H3): Tether starts again when it's opened, so the stop itself is gone.
    func testAStopLeavesANoteUntilGotIt() {
        launch(.stoppedIdle)
        let note = reveal(element("note.lastStop"))
        XCTAssertTrue(note.label.hasPrefix("Sharing stopped today at 4:00"), note.label)
        XCTAssertTrue(note.label.hasSuffix("No device was connected for 30 minutes."), note.label)
        XCTAssertEqual(label(of: "status.title"), "Sharing", "open again, it shares again")
        reveal(element("note.lastStop.gotIt")).tap()
        waitUntilGone(element("note.lastStop"))
    }

    func testABatteryStopSaysTheLevel() {
        launch(.stoppedBattery)
        let note = reveal(element("note.lastStop"))
        XCTAssertTrue(note.label.hasPrefix("Sharing stopped today at 4:00"), note.label)
        XCTAssertTrue(note.label.hasSuffix("The battery reached 19%."), note.label)
    }

    /// Every warning shows, the expiry first, and one note doesn't fold (M13).
    func testWarningsAllShowInOneOrder() {
        launch(.manyWarnings)
        XCTAssertEqual(reveal(element("battery.low")).label,
                       "Battery is at 15%, at or below your 20% stop level. Sharing stops when you leave Tether.")
        add(screenshot("home-many-warnings"))
        // Each pair read in one scroll position: a List drops rows far off screen.
        XCTAssertLessThan(reveal(element("app.expiry")).frame.maxY, element("stale.warning").frame.minY, "warnings in one order")
        XCTAssertLessThan(reveal(element("stale.warning")).frame.maxY, element("battery.low").frame.minY, "warnings in one order")
        XCTAssertLessThan(reveal(element("battery.low")).frame.maxY, element("note.lastStop").frame.minY, "notes after warnings")
        assertNowhere(element("notes.more"))
    }

    /// Three or more notes fold behind one link, under the warning, which never folds.
    func testThreeOrMoreNotesFoldBehindALink() {
        launch(.manyNotes)
        XCTAssertTrue(reveal(element("app.expiry")).exists)
        XCTAssertTrue(reveal(element("note.lastStop")).exists)
        let more = reveal(element("notes.more"))
        XCTAssertEqual(more.label, "3 more notes")
        add(screenshot("home-many-notes-folded"))
        assertNowhere(element("note.stopIgnored"), element("note.notifications"), element("note.stats"))
        reveal(element("notes.more")).tap()
        for id in ["note.stopIgnored", "note.notifications", "note.stats"] {
            XCTAssertTrue(reveal(element(id)).exists, id)
        }
        assertNowhere(element("notes.more"))
        // Dismissed down to two, which never fold.
        reveal(element("note.notifications.notNow")).tap()
        waitUntilGone(element("note.notifications"))
        reveal(element("note.stats.gotIt")).tap()
        waitUntilGone(element("note.stats"))
        XCTAssertTrue(reveal(element("note.stopIgnored")).exists)
        XCTAssertTrue(reveal(element("note.lastStop")).exists)
        assertNowhere(element("notes.more"))
    }

    /// Tether offers notifications on Home instead of iOS asking by itself (M7). Not now hides it
    /// (for good, which `NoticeOffer`'s unit tests cover: a demo always offers).
    func testHomeOffersNotifications() {
        launch(.askNotifications)
        XCTAssertEqual(reveal(element("note.notifications")).label, Copy.offerNotifications)
        XCTAssertEqual(label(of: "note.notifications.allow"), Copy.allowNotifications)
        reveal(element("note.notifications.notNow")).tap()
        waitUntilGone(element("note.notifications"))
    }

    /// A sideloaded build stops opening when its 7-day profile runs out, so the main screen says so first.
    func testAnExpiringBuildSaysToRefreshIt() {
        launch(.expiring)
        // Below the short top half when the iPhone Duo is folded like a laptop.
        let warning = reveal(element("app.expiry")).label
        XCTAssertNotNil(warning.range(of: #"^Tether stops opening in 2 days if it hasn't been refreshed since \S+ \S+\. Refresh it in SideStore or AltStore, or reinstall it, before then\.$"#,
                                      options: .regularExpression), warning)
    }

    func testNoExpiryWarningWithDaysToGo() {
        launch(.sharing)
        assertNowhere(element("app.expiry"))
    }

    func testSharingCountsOnlyConnectedDevices() {
        // The iPad's tunnel is up and the Windows PC's is not, so this is one device, not two.
        launch(.sharing)
        XCTAssertEqual(label(of: "status.title"), "Sharing")
        XCTAssertEqual(label(of: "status.headline"), "1 device connected")
    }

    func testSharingSaysHowToStop() {
        launch(.sharing)
        // At the foot of the screen, below the devices.
        XCTAssertEqual(reveal(element("status.stopHint")).label, Copy.stopHint)
        assertNowhere(element("status.hotspotHint"), element("status.hotspotPath"))
        assertNowhere(element("sharing.switch"), message: "no switch: the hotspot is the switch")
    }

    func testWaitingHasNoStopHint() {
        launch(.waiting)
        assertNowhere(element("status.stopHint"))
    }

    /// The carrier while sharing (#378): the demo's 5G and 20 of 20 pings to its DNS server, 1.1.1.1,
    /// at 38 ms, a minute before the demo's 6 PM, with Measure again.
    func testSharingShowsTheCarrier() {
        launch(.sharing)
        let network = reveal(element("carrier.network")).label
        XCTAssertTrue(sectionHeader("Carrier").exists)
        XCTAssertTrue(network.contains("Network") && network.contains("5G"), network)
        let ping = reveal(element("carrier.ping")).label
        XCTAssertTrue(ping.contains("Ping") && ping.contains("38 ms"), ping)
        XCTAssertTrue(reveal(element("carrier.jitter")).label.contains("6 ms"))
        XCTAssertTrue(reveal(element("carrier.lost")).label.contains("0 of 20"))
        let footer = reveal(element("carrier.footer")).label
        XCTAssertTrue(footer.hasPrefix("20 pings from this iPhone to your DNS server (1.1.1.1) at") && footer.contains("5:59"), footer)
        XCTAssertTrue(reveal(app.buttons["carrier.measure"].firstMatch).exists)
    }

    /// On an IPv6-only carrier with no IPv4 route, the carrier can't be measured yet, and the screen
    /// says so rather than a failure, and nothing about the devices, which no IPv4 ping can tell (#378).
    func testAnIPv6OnlyCarrierCantBeMeasuredYet() {
        launch(.nameNotAnswered)
        XCTAssertTrue(reveal(element("carrier.ping")).label.contains("Can't measure yet"))
        assertNowhere(element("carrier.jitter"), element("carrier.lost"), message: "nothing measured")
        let footer = reveal(element("carrier.footer")).label
        XCTAssertTrue(footer.contains("IPv6 only") && !footer.contains("get through"), footer)
    }

    /// Scrolled, Home never shows through the status bar: it looks the same with the title scrolled
    /// up behind it as it did at rest (#404).
    /// Also at the largest text size, where rows ran right through the clock.
    func testAScrolledHomeKeepsTheStatusBarClear() throws {
        let largest = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        for (appearance, arguments) in [(XCUIDevice.Appearance.light, []), (.dark, []), (.light, largest)] {
            XCUIDevice.shared.appearance = appearance
            launch(.limits, arguments: arguments)
            // The system's, so the strip is the status bar and not the gap under it, where the list may show.
            let bar = XCUIApplication(bundleIdentifier: "com.apple.springboard").statusBars.firstMatch
            guard bar.exists, bar.frame.height > 0 else { throw XCTSkip("no status bar to read") }
            // Between the clock and the icons. On an iPhone with a Home button the clock is in it, so it
            // mustn't turn a minute between the two screenshots.
            let second = Calendar.current.component(.second, from: Date())
            if second > 35 { Thread.sleep(forTimeInterval: Double(61 - second)) }
            let f = bar.frame
            let strip = CGRect(x: f.minX + f.width * 0.3, y: f.minY, width: f.width * 0.35, height: f.height)
            try assertUnchanged(strip, whenScrolling: element("status.title"), appearance)
            app.terminate()
        }
    }

    /// Nor does a device's screen show its big name behind the bar's (#404). The iPad: connected,
    /// so its screen is long enough to scroll on any iPhone.
    func testAScrolledDeviceScreenKeepsItsBarClear() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.sharing)
            openDevice("iPad")
            try assertUnchanged(app.navigationBars.firstMatch.frame, whenScrolling: element("device.status"), appearance)
            app.terminate()
        }
    }

    /// Nor the proxy's screen (#404).
    func testAScrolledProxyScreenKeepsItsBarClear() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.proxy)
            reveal(element("proxy.row"), maxSwipes: 14).tap()
            XCTAssertTrue(app.navigationBars["Proxy"].waitForExistence(timeout: 5), "the proxy's screen did not open")
            try assertUnchanged(app.navigationBars["Proxy"].frame, whenScrolling: element("proxy.status"), appearance)
            app.terminate()
        }
    }

    /// Nor do the sheets: scrolled, Settings' big title doesn't show behind its bar (#415).
    /// Also at the largest text size, where the ghost was larger and darker than the bar's title.
    func testAScrolledSettingsSheetKeepsItsBarClear() throws {
        for (appearance, arguments) in Self.appearances {
            XCUIDevice.shared.appearance = appearance
            launch(.sharing, arguments: arguments)
            openSettings()
            // The list's title, not the bar's: the bar keeps "Settings" for VoiceOver but doesn't show it.
            let title = app.collectionViews.staticTexts["Settings"]
            XCTAssertTrue(title.waitForExistence(timeout: 5), "Settings' title is missing")
            try assertUnchanged(app.navigationBars["Settings"].frame, whenScrolling: title, appearance)
            app.terminate()
        }
    }

    /// Nor the Add a device sheet's WireGuard steps (#415).
    func testAScrolledAddDeviceSheetKeepsItsBarClear() throws {
        for (appearance, arguments) in Self.appearances {
            XCUIDevice.shared.appearance = appearance
            launch(.sharing, arguments: arguments)
            openAddDevice()
            try assertUnchanged(app.navigationBars["Use WireGuard"].frame, whenScrolling: element("add.step1"), appearance)
            app.terminate()
        }
    }

    /// A row that opens something ends in a mark that says what (#411): Home's device rows and
    /// Settings' Diagnostics, Help and Share the log. A row that only shows more on the spot, like
    /// the wake help, has none. Read from the row's trailing end, where only the mark is drawn.
    func testRowsThatOpenSomethingEndInAMark() throws {
        launch(.sharing)
        try assertMark(true, at: reveal(element("device.iPad")), "a device's row")
        openSettings()
        for (id, marked) in [("settings.diagnostics", true), ("settings.help", true), ("settings.log", true), ("settings.wake", false)] {
            try assertMark(marked, at: reveal(element(id)), id)
        }
    }

    /// Whether anything stands out from the paper at the row's trailing end: the mark is in the
    /// secondary colour, well above the dot grid's 1.2:1, and nothing else is drawn there.
    private func assertMark(_ marked: Bool, at row: XCUIElement, _ name: String,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        waitUntilStill(row)
        let f = row.frame
        // A row's frame can run on under the iPhone Duo's clock column, where nothing is drawn.
        let maxX = min(f.maxX, app.windows.firstMatch.frame.maxX - trailingInset)
        // Short of the edge: on the open Duo what is behind the sheet starts right at it.
        let end = CGRect(x: maxX - 56, y: f.minY + 4, width: 54, height: max(f.height - 8, 1))
        let px = try pixels(of: end)
        let counts = Dictionary(px.map { ($0, 1) }, uniquingKeysWith: +)
        let paper = try XCTUnwrap(counts.max { $0.value < $1.value }?.key)
        let drawn = px.filter { ContrastReading.contrast($0, paper) >= 3 }.count
        if marked {
            XCTAssertGreaterThan(drawn, 10, "\(name) has no mark at its end", file: file, line: line)
        } else {
            XCTAssertEqual(drawn, 0, "\(name) has a mark, but it opens nothing", file: file, line: line)
        }
    }

    /// Light, dark, and light at the largest text size.
    private static let appearances: [(XCUIDevice.Appearance, [String])] = [
        (.light, []), (.dark, []),
        (.light, ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]),
    ]

    /// Scrolls `under` up behind `strip` and checks the strip didn't change: nothing in it stands out
    /// from how it looked at rest more than the dot grid does. Skips where the screen can't scroll that far.
    private func assertUnchanged(_ strip: CGRect, whenScrolling under: XCUIElement, _ appearance: XCUIDevice.Appearance,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        // Its clock is beside the screen, not over it: nothing scrolls under a status bar or a bar.
        if onIPhoneDuo { throw XCTSkip("the iPhone Duo has no status bar over the screen") }
        let mode = appearance == .dark ? "dark" : "light"
        waitUntilStill(under)
        let before = try pixels(of: strip)
        scroll(by: under.frame.midY - strip.midY)
        waitUntilStill(under)
        guard under.frame.minY < strip.maxY else {
            throw XCTSkip("the screen didn't scroll \(under.identifier) up behind \(strip): \(under.frame)")
        }
        let after = try pixels(of: strip)
        XCTAssertEqual(before.count, after.count, file: file, line: line)
        let changed = zip(before, after).filter { ContrastReading.contrast($0, $1) >= ContrastReading.decorationBelow }.count
        XCTAssertEqual(changed, 0, "\(changed) pixels of what scrolled show through, \(mode)", file: file, line: line)
    }

    private func pixels(of rect: CGRect) throws -> [UInt32] {
        let image = try XCTUnwrap(screenImage())
        let scale = CGFloat(image.width) / app.windows.firstMatch.frame.width
        let crop = try XCTUnwrap(image.cropping(to: CGRect(x: rect.minX * scale, y: rect.minY * scale,
                                                           width: rect.width * scale, height: rect.height * scale).integral))
        return try XCTUnwrap(ContrastReading.pixels(crop))
    }
}

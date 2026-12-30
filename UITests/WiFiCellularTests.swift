import XCTest

/// The cellular data switch while sharing over Wi-Fi (#507): in the question before it starts, on the
/// main screen, and what that says in each state. The demos' iPhone reaches the internet over the
/// Wi-Fi too, except with a VPN.
final class WiFiCellularTests: TetherUITestCase {
    private let help = "Uses this iPhone's cellular data even when the Wi-Fi has internet. Your carrier's data charges apply. A VPN stays in use, but Tether can't notice every VPN, or one the instant it starts."
    private let used = "Devices use this iPhone's cellular data."
    private let vpn = "A VPN is on, so devices follow this iPhone's internet connection."
    private let overWiFi = "Internet is going out over this Wi-Fi, not cellular."
    private let onlyThroughVPN = ["-sharing.onlyThroughVPN", "<true/>"]

    private var toggle: XCUIElement { app.switches["wifi.cellular"].firstMatch }

    func testTheQuestionHasTheSwitchOffAndOnItSharesOverCellularData() throws {
        try askAndShare("light")
    }

    func testTheSwitchOnTheCardCountsAtOnce() {
        launch(.wifiCellular)
        XCTAssertEqual(reveal(element("wifi.cellular.state")).label, used)
        XCTAssertFalse(element("wifi.internet").exists)
        flip(toggle)
        XCTAssertEqual(value(of: toggle), "0")
        waitUntilGone(element("wifi.cellular.state"))
        XCTAssertEqual(reveal(element("wifi.internet")).label, overWiFi, "the devices go out over the Wi-Fi again")
        flip(reveal(toggle))
        XCTAssertEqual(reveal(element("wifi.cellular.state")).label, used)
        assertNowhere(element("wifi.internet"))
    }

    func testWithCellularDataItSaysDevicesUseIt() throws {
        try check(cellular, "light")
    }

    func testWithAVPNItSaysDevicesFollowTheIPhone() throws {
        try check(behindVPN, "light")
    }

    func testWhenItCantCheckForAVPNItSaysTheWiFiMayBeUsed() throws {
        try check(unknownVPN, "light")
    }

    func testWithNoCellularDataItSaysDevicesHaveNoInternet() throws {
        try check(noCellular, "light")
    }

    /// Dark from before the first launch: changed later in a test, the simulator can stay light.
    func testInDarkModeTheQuestionAndEveryStatePassTheAccessibilityAudit() throws {
        XCUIDevice.shared.appearance = .dark
        try askAndShare("dark")
        for state in [cellular, behindVPN, unknownVPN, noCellular] {
            try check(state, "dark")
        }
    }

    /// Only share through a VPN wins: the question's own notice comes first, and the switch changes
    /// nothing it says about the Wi-Fi.
    func testUnderOnlyShareThroughAVPNTheQuestionSaysThatFirst() {
        launch(.wifiWaiting, arguments: onlyThroughVPN)
        reveal(element("wifi.share")).tap()
        flip(toggle)
        XCTAssertEqual(value(of: toggle), "1")
        XCTAssertEqual(label(of: "wifi.confirm.devices"),
                       "Your 2 devices can use this iPhone's cellular data. If the Wi-Fi has its own internet, they use that instead.")
        XCTAssertLessThan(element("wifi.confirm.vpn").frame.minY, toggle.frame.minY)
    }

    /// Kept out with no VPN, the status card says why, and nothing under the switch says otherwise.
    func testKeptOutForNoVPNTheCardSaysOnlyThat() throws {
        launch(.wifiCellular, arguments: onlyThroughVPN)
        XCTAssertTrue(element("vpn.blocked").waitForExistence(timeout: 5))
        XCTAssertEqual(value(of: reveal(toggle)), "1")
        reveal(element("wifi.cellular.help"))
        assertNowhere(element("wifi.cellular.state"))
    }

    func testOnlyShareThroughAVPNWithOneOnSaysDevicesFollowTheIPhone() {
        launch(.wifiCellularVPN, arguments: onlyThroughVPN)
        XCTAssertEqual(reveal(element("wifi.cellular.state")).label, vpn)
        XCTAssertFalse(element("vpn.blocked").exists)
    }

    func testAtTheLargestTextSizeTheSwitchCanStillBeUsed() {
        launch(.wifiCellular, arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        XCTAssertEqual(value(of: reveal(toggle, maxSwipes: 30)), "1")
        flip(toggle)
        XCTAssertEqual(value(of: toggle), "0")
    }

    /// The question with the switch turned on there, then what the card says once shared.
    private func askAndShare(_ appearance: String) throws {
        launch(.wifiWaiting)
        reveal(element("wifi.share")).tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(value(of: toggle), "0", "off unless turned on")
        XCTAssertEqual(label(of: "wifi.cellular.help"), help)
        XCTAssertEqual(label(of: "wifi.confirm.devices"),
                       "Your 2 devices can use this iPhone's cellular data. If the Wi-Fi has its own internet, they use that instead.")
        flip(toggle)
        XCTAssertEqual(value(of: toggle), "1")
        XCTAssertEqual(label(of: "wifi.confirm.devices"), "Your 2 devices can use this iPhone's cellular data.")
        XCTAssertFalse(element("wifi.cellular.state").exists, "nothing is shared yet")
        keepScreenshot("sheet", appearance)
        try audit(underSheet: true)
        element("wifi.start").tap()
        waitUntilGone(element("wifi.confirm.title"))
        XCTAssertEqual(reveal(element("wifi.cellular.state")).label, used)
        XCTAssertEqual(value(of: toggle), "1", "the card's switch is the same one")
    }

    private typealias State = (scenario: Scenario, name: String, says: String, internetOverWiFi: Bool)
    private var cellular: State { (.wifiCellular, "cellular", used, false) }
    private var behindVPN: State { (.wifiCellularVPN, "vpn", vpn, false) }
    private var unknownVPN: State {
        (.wifiCellularUnknownVPN, "unknownVPN",
         "Tether couldn't check for a VPN, so devices follow this iPhone's internet connection and may use the Wi-Fi.", true)
    }
    private var noCellular: State {
        (.wifiNoCellular, "noCellular", "Cellular data isn't available, so devices have no internet through Tether.", false)
    }

    /// The card in one state, with the audit at the top and at the switch.
    private func check(_ state: State, _ appearance: String, file: StaticString = #filePath, line: UInt = #line) throws {
        launch(state.scenario)
        try audit()
        XCTAssertEqual(element("wifi.internet").exists, state.internetOverWiFi, state.name, file: file, line: line)
        XCTAssertEqual(reveal(element("wifi.cellular.help")).label, help, state.name, file: file, line: line)
        XCTAssertEqual(element("wifi.cellular.state").label, state.says, file: file, line: line)
        XCTAssertEqual(value(of: toggle), "1", state.name, file: file, line: line)
        keepScreenshot(state.name, appearance)
        // On the iPhone Duo the audit hangs here in this one state, see TESTING.md. The others have the
        // same switch and texts.
        if !(onIPhoneDuo && state.scenario == .wifiCellular) { try audit() }
    }

    private func keepScreenshot(_ name: String, _ appearance: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "\(name)-\(appearance)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}

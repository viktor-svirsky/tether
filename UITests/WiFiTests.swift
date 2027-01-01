import XCTest

/// Sharing over the Wi-Fi network the iPhone is on (#60). The demos' network gives the iPhone 192.168.1.23.
final class WiFiTests: TetherUITestCase {
    private let endpoint = "192.168.1.23:51820"
    private let hotspotEndpoint = Copy.ltr("172.20.10.1:51820")

    func testOnAWiFiSharingIsOfferedConfirmedAndStarted() throws {
        launch(.wifiWaiting)
        XCTAssertEqual(reveal(element("wifi.offer.title")).label, "Or share over Wi-Fi")
        XCTAssertEqual(label(of: "wifi.offer.detail"),
                       "For devices on the Wi-Fi this iPhone is on. The Wi-Fi network doesn't need its own internet.")
        reveal(element("wifi.share")).tap()
        XCTAssertEqual(label(of: "wifi.confirm.title"), "Share over the Wi-Fi you're on?")
        XCTAssertEqual(label(of: "wifi.confirm.devices"),
                       "Your 2 devices can use this iPhone's cellular data. If the Wi-Fi has its own internet, they use that instead.")
        XCTAssertEqual(label(of: "wifi.confirm.others"),
                       "Others on it may see this iPhone. Only devices with your WireGuard codes get through. Share on a network you trust.")
        XCTAssertEqual(label(of: "wifi.confirm.stops"), "Stops if this iPhone leaves the Wi-Fi or its address changes.")
        XCTAssertFalse(element("wifi.confirm.vpn").exists, "Only share through a VPN is off")
        try audit(underSheet: true)
        element("wifi.start").tap()
        waitUntilGone(element("wifi.confirm.title"))
        XCTAssertTrue(element("wifi.address").waitForExistence(timeout: 5))
        XCTAssertEqual(label(of: "status.title"), Copy.noDeviceConnected, "nothing has connected yet")
    }

    func testClosingTheQuestionSharesNothing() {
        launch(.wifiWaiting)
        reveal(element("wifi.share")).tap()
        XCTAssertTrue(element("wifi.confirm.title").waitForExistence(timeout: 5))
        element("wifi.confirm.close").tap()
        waitUntilGone(element("wifi.confirm.title"))
        XCTAssertEqual(label(of: "status.title"), Copy.waitingForDevice)
        XCTAssertFalse(element("wifi.address").exists)
    }

    func testOnlyShareThroughAVPNSaysADroppedOneCanLetTrafficOut() {
        launch(.wifiWaiting, arguments: ["-sharing.onlyThroughVPN", "<true/>"])
        reveal(element("wifi.share")).tap()
        XCTAssertEqual(label(of: "wifi.confirm.vpn"),
                       "If a VPN on this iPhone drops, your devices' traffic may go out unprotected.")
    }

    func testSharingOverWiFiShowsTheAddressAndNothingOfTheHotspotOrProxy() throws {
        launch(.wifiSharing)
        XCTAssertEqual(label(of: "status.headline"), "Over Wi-Fi · 1 device connected")
        XCTAssertEqual(label(of: "wifi.address"), "This iPhone's address")
        XCTAssertEqual(value(of: element("wifi.address")), endpoint)
        XCTAssertEqual(label(of: "wifi.addedBefore"), "Added a device before? Its Endpoint in WireGuard must match this.")
        try audit()
        XCTAssertEqual(reveal(element("wifi.stop")).label, "Stop sharing")
        XCTAssertEqual(reveal(element("wifi.cantConnect")).label,
                       "Can't connect? Some public Wi-Fi keeps devices apart. Use the hotspot there.")
        assertNowhere(element("wifi.internet"), element("carrier.ping"), element("proxy.row"), element("status.stopHint"), element("status.hotspotPath"))
    }

    func testItSaysWhenTheInternetGoesOutOverTheWiFi() throws {
        launch(.wifiInternet)
        XCTAssertEqual(label(of: "wifi.internet"), "Internet is going out over this Wi-Fi, not cellular.")
        XCTAssertEqual(value(of: element("wifi.address")), endpoint, "a notice only: it shares all the same")
        try audit()
    }

    func testStopSharingGoesBackToTheOffer() {
        launch(.wifiSharing)
        reveal(element("wifi.stop")).tap()
        XCTAssertEqual(label(of: "status.title"), Copy.waitingForDevice)
        XCTAssertTrue(reveal(element("wifi.share")).exists)
        assertNowhere(element("wifi.address"), element("wifi.stopped.title"))
    }

    /// A travel router's own VPN client may not connect on its own Wi-Fi, so no router is named there.
    func testAtTheLargestTextSizeAComputerIsOfferedWithoutARouter() {
        launch(.wifiSharing, arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        reveal(element("add.open"), maxSwipes: 30).tap()
        XCTAssertEqual(reveal(element("add.kind.computer"), maxSwipes: 30).label, "Computer")
    }

    func testADevicesScreenSaysWhatGoesInEndpoint() {
        launch(.wifiSharing)
        reveal(element("wifi.howTo")).tap()
        app.buttons["iPad"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["iPad"].waitForExistence(timeout: 5))
        XCTAssertEqual(reveal(element("device.wifi.title")).label, "Use this iPad over Wi-Fi")
        XCTAssertEqual(reveal(element("device.wifi.how")).label,
                       "In WireGuard on the iPad, edit the tunnel and replace Endpoint with this iPhone's address:")
        XCTAssertEqual(value(of: reveal(element("device.wifi.address"))), endpoint)
        XCTAssertEqual(reveal(element("device.wifi.back")).label, "For the hotspot again, put back \(hotspotEndpoint).")
        reveal(element("device.wifi.copy")).tap()
        XCTAssertTrue(element("device.copied").waitForExistence(timeout: 5))
    }

    /// With the iPhone's name answered there, one Endpoint does for Wi-Fi and the hotspot, and the
    /// address is what's left for a device that can't look the name up.
    func testWithTheNameAnsweredItIsWhatGoesInEndpoint() throws {
        launch(.wifiNamed)
        let name = try XCTUnwrap(value(of: element("wifi.address")) as String?)
        XCTAssertTrue(name.contains("tether-") && name.contains(".local:51820"), name)
        XCTAssertEqual(label(of: "wifi.fallback"), "If a device can't find that name, use \(Copy.ltr(endpoint)) instead.")
        try audit()
        reveal(element("wifi.howTo")).tap()
        app.buttons["iPad"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["iPad"].waitForExistence(timeout: 5))
        XCTAssertEqual(value(of: reveal(element("device.wifi.address"))), name)
        XCTAssertEqual(reveal(element("device.wifi.back")).label,
                       "If the iPad can't find that name, use \(Copy.ltr(endpoint)) instead, and put back \(hotspotEndpoint) for the hotspot.")
    }

    func testAddingADeviceStartsWithWireGuardAndHasNoWebPage() {
        launch(.wifiSharing)
        reveal(element("add.open")).tap()
        XCTAssertTrue(element("add.step1").waitForExistence(timeout: 5), "no question on Wi-Fi: there's no proxy")
        XCTAssertFalse(element("add.question").exists)
        XCTAssertTrue(label(of: "add.step1").contains("Install WireGuard on the new device"))
        XCTAssertEqual(label(of: "add.install"),
                       "Do this first: this Wi-Fi may have no internet. It's free in the App Store, Google Play, or at wireguard.com/install.")
        XCTAssertTrue(label(of: "add.step2").contains("Join the same Wi-Fi"))
        XCTAssertEqual(label(of: "add.joinWiFi"), "The one this iPhone is on.")
        XCTAssertEqual(reveal(element("add.private")).label, "Keep the code private: it lets a device use your data.")
        XCTAssertEqual(reveal(element("add.turnOn")).label,
                       "This ticks off by itself. Nothing happening? Some Wi-Fi keeps devices apart: use the hotspot there.")
        reveal(addDeviceKind(.computer)).tap()
        XCTAssertTrue(reveal(element("add.share")).isHittable, "a computer gets the file")
        XCTAssertEqual(reveal(element("add.private")).label, "Keep the file private: it lets a device use your data.")
        XCTAssertFalse(element("add.address").exists, "no web page on Wi-Fi")
        XCTAssertFalse(element("add.router").exists, "a router isn't for Wi-Fi")
        XCTAssertFalse(element("add.laptop").exists)
        XCTAssertFalse(element("add.laptopLater").exists)
    }

    func testLeavingTheWiFiSaysSoAndOffersTheHotspotFirst() throws {
        launch(.wifiLeft)
        XCTAssertEqual(label(of: "wifi.stopped.title"), "Wi-Fi sharing stopped")
        XCTAssertEqual(label(of: "wifi.stopped.detail"),
                       "This iPhone left the Wi-Fi or joined another. Your devices are disconnected.")
        try audit()
        XCTAssertEqual(reveal(element("wifi.stopped.hotspot")).label,
                       "For the hotspot, turn it on and join it from the other device. Any device set to the Wi-Fi address needs its Endpoint in WireGuard put back to what it was on the hotspot (usually \(hotspotEndpoint)).")
        XCTAssertLessThan(reveal(element("add.open")).frame.minY, element("wifi.share").frame.minY)
    }

    func testANewAddressPutsSharingAgainFirst() {
        launch(.wifiAddressChanged)
        XCTAssertEqual(label(of: "wifi.stopped.title"), "This iPhone's Wi-Fi address changed")
        XCTAssertEqual(label(of: "wifi.stopped.detail"),
                       "Sharing stopped. Tap Share over Wi-Fi. Then, on each device set to the old address, change Endpoint in WireGuard to the new one shown. No need to add them again.")
        XCTAssertEqual(reveal(element("wifi.stopped.hotspot")).label,
                       "Or turn on Personal Hotspot and join it from the other device. If a device's Endpoint has a Wi-Fi address, put back what it was on the hotspot (usually \(hotspotEndpoint)).")
        let add = reveal(element("add.open")) // scrolls, so both are measured after it
        XCTAssertLessThan(element("wifi.share").frame.minY, add.frame.minY)
        reveal(element("wifi.share")).tap()
        XCTAssertEqual(label(of: "wifi.confirm.title"), "Share over the Wi-Fi you're on?")
    }

    func testAnInterruptionSaysSoAndGotItPutsTheHintBack() {
        launch(.wifiInterrupted)
        XCTAssertEqual(label(of: "wifi.stopped.title"), "Wi-Fi sharing stopped")
        XCTAssertEqual(label(of: "wifi.stopped.detail"),
                       "Tether couldn't watch the network for a while, during a phone call, for example. Your devices are disconnected.")
        reveal(element("wifi.stopped.gotIt")).tap()
        waitUntilGone(element("wifi.stopped.title"))
        XCTAssertTrue(element("status.hotspotHint").waitForExistence(timeout: 5))
        XCTAssertTrue(reveal(element("wifi.share")).exists)
    }

    func testADNSServerOnTheWiFiSaysTheDefaultIsUsed() {
        launch(.wifiSharing, arguments: ["-newDevices.dns", "other", "-newDevices.dnsOther", "192.168.1.53"])
        openSettings()
        XCTAssertEqual(reveal(element("newDevices.wifiSkipsDNS")).label,
                       "That server is on this Wi-Fi, so sharing over Wi-Fi uses the default one.")
    }
}

import XCTest

/// Local Network off for Tether: no device can connect, so the status card says so, with the way to Settings.
/// So does Add a device, since its sheet covers the card while a device is being set up.
final class LocalNetworkWarningTests: TetherUITestCase {
    func testLocalNetworkOffTurnsTheStatusCardIntoTheWarning() throws {
        launch(.localNetworkDenied)
        XCTAssertEqual(label(of: "status.title"), "Devices can't connect", "not Sharing: nothing reaches the devices")
        XCTAssertEqual(label(of: "status.headline"), "Local Network is off for Tether")
        XCTAssertEqual(label(of: "localNetwork.problem"), "iOS blocks Tether's answers to your devices until it's on.")
        XCTAssertEqual(element("localNetwork.open").label, "Turn on in iOS Settings")
        assertNowhere(element("traffic.speeds"), element("status.stopHint"))
        try audit()
    }

    /// At the top of Add a device, before a device scans a code that can't work yet (#184).
    func testLocalNetworkOffShowsAtTheTopOfAddADevice() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.localNetworkDenied)
            openAddDevice()
            XCTAssertEqual(reveal(element("add.localNetwork.title")).label, "Local Network is off for Tether")
            XCTAssertLessThan(element("add.localNetwork.title").frame.maxY, element("add.step1").frame.minY, "above the steps")
            XCTAssertEqual(label(of: "add.localNetwork.problem"), "iOS blocks Tether's answers to your devices until it's on.")
            XCTAssertEqual(reveal(element("add.localNetwork.open")).label, "Turn on in iOS Settings")
            assertNowhere(text(containing: "This ticks off by itself"), message: "it won't, until Local Network is on")
            // On a short screen like the iPhone Duo's, the main screen shows above the sheet.
            try audit(underSheet: onIPhoneDuo)
            app.terminate()
        }
    }

    func testWithAccessThereIsNoWarning() {
        launch(.sharing)
        XCTAssertEqual(label(of: "status.title"), "Sharing")
        assertNowhere(element("localNetwork.problem"), element("localNetwork.open"))
        openAddDevice()
        reveal(element("add.step4"))
        XCTAssertTrue(text(containing: "This ticks off by itself when it connects.").exists)
        assertNowhere(element("add.localNetwork.title"), element("add.localNetwork.open"))
    }
}

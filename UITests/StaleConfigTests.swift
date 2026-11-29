import XCTest

/// A device keeps trying to connect with a config that no longer works (#89): the main screen says
/// so, and so does Add a device's last step, where someone adding it again would be.
final class StaleConfigTests: TetherUITestCase {
    func testTheMainScreenSaysADeviceHasAConfigThatNoLongerWorks() throws {
        launch(.staleConfig)
        XCTAssertEqual(reveal(element("stale.warning")).label,
                       "A device is trying to connect with a config that no longer works. Delete its tunnel in WireGuard, then add the device again.")
        XCTAssertEqual(label(of: "status.title"), "Sharing", "the devices that work still do")
        try audit()
    }

    func testAddADevicesLastStepSaysSoToo() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.staleConfig)
            openAddDevice()
            XCTAssertEqual(reveal(element("add.stale")).label,
                           "A device is trying to connect with a config that no longer works. If it's this one, delete its tunnel in WireGuard and scan the code or get the file again.")
            assertNowhere(text(containing: "This ticks off by itself"))
            // Back to the top: scrolled down to the warning, the first line sits under the sheet header.
            reveal(element("add.install"))
            // On a short screen like the iPhone Duo's, the main screen shows above the sheet.
            try audit(underSheet: onIPhoneDuo)
            app.terminate()
        }
    }

    func testNoKnockNoWarning() {
        launch(.sharing)
        assertNowhere(element("stale.warning"))
        openAddDevice()
        assertNowhere(element("add.stale"))
    }
}

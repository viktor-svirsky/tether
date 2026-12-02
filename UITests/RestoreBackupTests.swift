import XCTest

/// Settings > Restore from a backup (#372), from the Restore sheet on: the `restoreBackup` demo opens
/// it on a backup made at launch with another server key, holding the iPad (its own key, so not
/// this iPhone's iPad), a MacBook whose saved name has a control character, the proxy, and the 15th as
/// the reset day. Files, which picks the file, isn't Tether's to test. The crypto and the session's
/// side are covered by the unit tests (BackupTests, BackupRestoreTests).
final class RestoreBackupTests: TetherUITestCase {
    /// DemoState.backupPassphrase.
    private let passphrase = "demo backup passphrase"

    private func open(_ scenario: Scenario = .restoreBackup, with typed: String) {
        launch(scenario, screen: "restore.passphrase")
        XCTAssertTrue(element("restore.file").label.hasSuffix(".tetherbackup"))
        let field = element("restore.passphrase")
        field.tap()
        field.typeText(typed)
        element("restore.open").tap()
    }

    func testAWrongPassphraseSaysTetherCantOpenIt() {
        open(with: "not the passphrase")
        let problem = element("restore.problem")
        XCTAssertTrue(problem.waitForExistence(timeout: 10))
        XCTAssertEqual(problem.label, "Tether can't open this backup. Check the passphrase. If it's right, the file is damaged.")
        XCTAssertTrue(element("restore.passphrase").exists, "the passphrase stays to fix")
    }

    func testABackupFromANewerTetherSaysUpdate() {
        open(.restoreBackupNewer, with: passphrase)
        let problem = element("restore.problem")
        XCTAssertTrue(problem.waitForExistence(timeout: 10))
        XCTAssertEqual(problem.label, "This backup is from a newer Tether. Update Tether, then restore it.")
    }

    /// The preview names the backup's devices as they'll be saved, and the devices here that stop
    /// connecting. Restore asks first, then the main screen lists the backup's devices and Settings
    /// has its reset day.
    func testThePreviewThenRestoreReplacesTheDevicesAndSettings() throws {
        open(with: passphrase)
        XCTAssertTrue(element("restore.made").waitForExistence(timeout: 10), "no preview")
        XCTAssertTrue(element("restore.made").label.hasPrefix("Made on Oct 17, 2026 by Tether "), element("restore.made").label)
        XCTAssertTrue(reveal(element("restore.device.iPad")).exists)
        XCTAssertTrue(reveal(element("restore.device.MacBook")).exists, "the name as restore saves it")
        XCTAssertTrue(reveal(element("restore.proxy")).label.contains("Proxy"))
        XCTAssertTrue(reveal(element("restore.missing.iPad")).label.contains("Stops connecting after the restore."))
        XCTAssertTrue(reveal(element("restore.missing.Windows PC")).exists)
        try audit()
        reveal(element("restore.restore")).tap()
        let message = text(containing: "Tether uses the backup's keys and settings.")
        XCTAssertTrue(message.waitForExistence(timeout: 5), "it asks first")
        XCTAssertTrue(message.label.contains("iPad and Windows PC aren't in it and stop connecting."), message.label)
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "Restore", "restore.restore")).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        // The Restore sheet closes on Settings, which shows the backup's reset day.
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        waitUntilGone(element("restore.restore"))
        let menu = reveal(app.buttons["sharing.resetDay"].firstMatch)
        XCTAssertTrue(menu.label.contains("15th") || value(of: menu) == "15th", "the backup's reset day: \(menu.label)")
        app.buttons["settings.done"].tap()
        XCTAssertTrue(reveal(element("device.MacBook")).exists)
        assertNowhere(element("device.Windows PC"), message: "not in the backup")
    }
}

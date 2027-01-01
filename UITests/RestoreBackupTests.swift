import XCTest

/// Settings > Restore from a backup (#372), from the Restore sheet on: the `restoreBackup` demo opens
/// it on a backup made at launch with another server key, holding the iPad (its own key, so not
/// this iPhone's iPad), a MacBook whose saved name has a control character, the proxy, the 15th as
/// the reset day, and Only share through a VPN off, as the demo has it. `restoreBackupNewDevice` adds
/// a device that connects with Add a device's code just before Restore is confirmed. The demos hand
/// their backup over as a file tapped in Files (#383), through the same code as `onOpenURL`, and
/// `restoreOpenedFile` does it on the first launch. Files, which picks the file, and iOS handing it to
/// Tether, aren't Tether's to test. The crypto and the session's side are covered by the unit tests
/// (BackupTests, BackupRestoreTests).
final class RestoreBackupTests: TetherUITestCase {
    /// DemoState.backupPassphrase.
    private let passphrase = "demo backup passphrase"

    private func open(_ scenario: Scenario = .restoreBackup, with typed: String, arguments: [String] = []) {
        launch(scenario, arguments: arguments, screen: "restore.passphrase")
        XCTAssertTrue(element("restore.file").label.hasSuffix(".tetherbackup"))
        let field = element("restore.passphrase")
        field.tap()
        field.typeText(typed)
        element("restore.open").tap()
    }

    /// The passphrase is a field you can see, a box like Add a device's Name, not a word and a faint
    /// copy of it, and Open, before there's a passphrase to open with, reads as off but legible (#407).
    func testThePassphraseLooksLikeAFieldAndOpenStaysLegible() throws {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            launch(.restoreBackup, screen: "restore.passphrase")
            let box = element("restore.passphraseBox")
            XCTAssertTrue(box.exists, "the field has a box")
            XCTAssertGreaterThanOrEqual(box.frame.height, 44, "a box, not only the text's line")
            let prompt = try XCTUnwrap(weakestTextContrast(of: element("restore.passphrase")), "no prompt drawn")
            XCTAssertGreaterThanOrEqual(prompt, 4.5, "the prompt reads, not a faint copy of the title")
            let open = reveal(element("restore.open"))
            waitUntilStill(open)
            XCTAssertFalse(open.isEnabled)
            XCTAssertGreaterThanOrEqual(textContrast(of: open), 4.5, "Open's text on its fill, \(appearance == .dark ? "dark" : "light")")
            app.terminate()
        }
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
        XCTAssertTrue(reveal(element("restore.cutOff.iPad")).label.contains("Not in the backup. Stops connecting after the restore."))
        XCTAssertTrue(reveal(element("restore.cutOff.Windows PC")).exists)
        try audit()
        reveal(element("restore.restore")).tap()
        let message = text(containing: "Tether uses the backup's keys and settings.")
        XCTAssertTrue(message.waitForExistence(timeout: 5), "it asks first")
        XCTAssertTrue(message.label.contains("iPad and Windows PC stop connecting. The rest drop"), message.label)
        XCTAssertFalse(message.label.contains("Add a device's code"), "no code works: \(message.label)")
        confirmRestore()
        // The Restore sheet closes on Settings, which shows the backup's reset day.
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        waitUntilGone(element("restore.restore"))
        let menu = reveal(app.buttons["sharing.resetDay"].firstMatch)
        XCTAssertTrue(menu.label.contains("15th") || value(of: menu) == "15th", "the backup's reset day: \(menu.label)")
        app.buttons["settings.done"].tap()
        XCTAssertTrue(reveal(element("device.MacBook")).exists)
        assertNowhere(element("device.Windows PC"), message: "not in the backup")
    }

    /// A guest whose time is over (#525) is listed apart from the devices that come back, with why, and
    /// isn't there after the restore.
    func testAGuestWhoseTimeIsOverIsntRestored() throws {
        open(.restoreBackupGuest, with: passphrase)
        XCTAssertTrue(element("restore.made").waitForExistence(timeout: 10), "no preview")
        XCTAssertTrue(reveal(element("restore.device.MacBook")).exists)
        XCTAssertTrue(reveal(app.staticTexts["Not restored"]).exists)
        let guest = reveal(element("restore.cutOff.Anna's laptop"))
        XCTAssertTrue(guest.label.contains("Its guest time is over."), guest.label)
        XCTAssertFalse(element("restore.device.Anna's laptop").exists, "not among the ones in the backup")
        try audit()
        reveal(element("restore.restore")).tap()
        XCTAssertTrue(text(containing: "Tether uses the backup's keys and settings.").waitForExistence(timeout: 5), "it asks first")
        confirmRestore()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        waitUntilGone(element("restore.restore"))
        app.buttons["settings.done"].tap()
        XCTAssertTrue(reveal(element("device.MacBook")).exists)
        assertNowhere(element("device.Anna's laptop"), message: "its time is over")
    }

    /// The preview lists the settings the restore changes, old to new, in Settings' words: the reset
    /// day, not Only share through a VPN, which the backup has as it is here.
    func testThePreviewListsOnlyTheSettingsThatChange() throws {
        open(with: passphrase)
        XCTAssertTrue(element("restore.made").waitForExistence(timeout: 10), "no preview")
        let resetDay = reveal(element("restore.setting.Data counts reset on"))
        XCTAssertEqual(resetDay.label, "Data counts reset on, 1st, changes to 15th", "read as words, not an arrow")
        assertNowhere(element("restore.setting.Only share through a VPN"), message: "unchanged")
        XCTAssertFalse(element("restore.settings").exists, "no bare Settings row")
        try audit()
    }

    /// A device connects with Add a device's code, closed a moment ago, between the tap on Restore
    /// and the confirmation (#388). The confirmation said the code stops working. Nothing is restored:
    /// the sheet says the devices changed and lists the new one, with no dialog coming back by itself.
    /// Restore tapped again names it, and restores.
    func testADeviceThatConnectsBeforeTheConfirmationStopsTheRestore() throws {
        open(.restoreBackupNewDevice, with: passphrase)
        XCTAssertTrue(element("restore.made").waitForExistence(timeout: 10), "no preview")
        XCTAssertTrue(reveal(element("restore.cutOff.Windows PC")).exists)
        let restore = reveal(element("restore.restore"))
        // Its row would be right above the button. Not `assertNowhere`: scrolling back to the top closes the sheet.
        XCTAssertFalse(element("restore.cutOff.Device").exists, "not connected yet as far as Tether knows")
        restore.tap()
        let message = text(containing: "Tether uses the backup's keys and settings.")
        XCTAssertTrue(message.waitForExistence(timeout: 5), "it asks first")
        XCTAssertTrue(message.label.contains("iPad and Windows PC stop connecting."), message.label)
        XCTAssertTrue(message.label.contains("Add a device's code stops working too."), message.label)
        confirmRestore()
        let problem = element("restore.problem")
        XCTAssertTrue(problem.waitForExistence(timeout: 5), "it says the devices changed")
        XCTAssertEqual(problem.label, Copy.restoreDevicesChanged)
        waitUntilGone(message)
        XCTAssertFalse(text(containing: "Tether uses the backup's keys and settings.").exists, "no dialog by itself")
        XCTAssertTrue(reveal(element("restore.cutOff.Device")).label.contains("Not in the backup."))
        try audit()
        reveal(element("restore.restore")).tap()
        let again = text(containing: "Tether uses the backup's keys and settings.")
        XCTAssertTrue(again.waitForExistence(timeout: 5))
        XCTAssertTrue(again.label.contains("iPad, Windows PC and Device stop connecting."), again.label)
        confirmRestore()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        waitUntilGone(element("restore.restore"))
    }

    /// A backup tapped in Files on the first launch (#383), as on a new iPhone: the screen about Local
    /// Network comes first, and its Continue goes on to Settings' Restore sheet with the file, which opens.
    func testABackupOpenedOnTheFirstLaunchWaitsForTheIntroThenOpensRestore() {
        launch(.restoreOpenedFile, screen: "intro.title")
        sleep(3) // past the 600 ms Settings waits, so the check means something
        XCTAssertFalse(element("restore.passphrase").exists, "not over the intro")
        element("intro.continue").tap()
        let field = element("restore.passphrase")
        XCTAssertTrue(field.waitForExistence(timeout: 10), "no Restore sheet after Continue")
        XCTAssertEqual(element("restore.file").label, "Tether backup 2026-10-17.tetherbackup")
        field.tap()
        field.typeText(passphrase)
        element("restore.open").tap()
        XCTAssertTrue(element("restore.made").waitForExistence(timeout: 10), "no preview")
        XCTAssertTrue(reveal(element("restore.device.MacBook")).exists)
        element("backup.close").tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "Restore closes on Settings")
    }

    /// The longest question, on the smallest iPhone at the largest text size: all of it can be read,
    /// to its last line, before the red button, and Cancel restores nothing.
    func testTheLongestQuestionCanBeReadBeforeRestoring() {
        open(.restoreBackupLong, with: passphrase, arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        XCTAssertTrue(element("restore.made").waitForExistence(timeout: 10), "no preview")
        reveal(element("restore.restore"), maxSwipes: 60).tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "it asks first")
        let message = alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Tether uses the backup's keys and settings.")).firstMatch
        XCTAssertTrue(message.exists)
        XCTAssertTrue(message.label.contains("Work laptop with the broken Wi-Fi card"), message.label)
        XCTAssertTrue(message.label.contains("Add a device's code stops working too."), message.label)
        let restore = alert.buttons["Restore"], cancel = alert.buttons["Cancel"]
        XCTAssertTrue(restore.isHittable && cancel.isHittable)
        add(screenshot("restore-question-top"))
        // The text scrolls above the buttons, up to its last line.
        let window = app.windows.firstMatch.frame
        var swipes = 0
        while message.frame.maxY > min(restore.frame.minY, cancel.frame.minY), swipes < 20 {
            let from = alert.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -window.height / 4)), withVelocity: .slow, thenHoldForDuration: 0.1)
            swipes += 1
        }
        add(screenshot("restore-question-end"))
        XCTAssertLessThanOrEqual(message.frame.maxY, min(restore.frame.minY, cancel.frame.minY) + 1, "the end of the text can't be reached")
        cancelAlert()
        XCTAssertTrue(element("restore.restore").waitForExistence(timeout: 5))
    }

    /// The alert's Restore, not the sheet's.
    private func confirmRestore() {
        let confirm = app.alerts.buttons["Restore"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
    }
}

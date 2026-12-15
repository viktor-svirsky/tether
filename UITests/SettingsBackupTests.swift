import XCTest

/// Settings > Backup (#372): its two rows and their help, the rows off while the keys can't be read,
/// and the Back up sheet's passphrase rule. The Restore sheet is in RestoreBackupTests, and the file
/// and its encryption in the unit tests (BackupTests, BackupRestoreTests).
final class SettingsBackupTests: TetherUITestCase {
    static let help = "The file has the key every device connects with. Anyone with the file and its passphrase can pose as this Tether to your devices, so keep it private. Tether can't recover a lost passphrase."

    private func openBackUp() {
        openSettings()
        reveal(element("backup.make")).tap()
        XCTAssertTrue(app.navigationBars["Back up"].waitForExistence(timeout: 5), "the Back up sheet did not open")
    }

    /// Replaces what the field holds. A secure field may clear itself at the first key after it's
    /// focused again, so it's emptied with deletes either way.
    private func type(_ text: String, into id: String) {
        let field = element(id)
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20) + text)
    }

    /// Back up with its line, then Restore from a backup, and the (i).
    func testTheBackupSectionHasItsRowsAndHelp() {
        launch(.sharing)
        openSettings()
        let make = reveal(element("backup.make"))
        XCTAssertTrue(make.label.contains("Back up"), make.label)
        XCTAssertTrue(make.label.contains("Your devices' keys and these settings, locked with a passphrase."), make.label)
        let restore = reveal(element("backup.restore"))
        XCTAssertTrue(restore.label.contains("Restore from a backup"), restore.label)
        XCTAssertTrue(restore.isEnabled)
        XCTAssertLessThan(make.frame.maxY, restore.frame.minY + 1, "Back up is above Restore")
        XCTAssertTrue(sectionHeader("Backup").exists)
        XCTAssertEqual(showHelp("backup", "backup.footer").label, Self.help)
    }

    /// With the Keychain locked there's nothing to back up or compare a backup with: both rows are off.
    func testBothRowsAreOffWhileTetherCantReadItsKeys() {
        launch(.wireGuardLocked)
        openSettings()
        let make = reveal(element("backup.make"))
        XCTAssertTrue(make.label.contains("Not while Tether can't read its keys."), make.label)
        XCTAssertFalse(make.isEnabled, "Back up")
        XCTAssertFalse(reveal(element("backup.restore")).isEnabled, "Restore from a backup")
    }

    /// Make the backup waits for 12 characters typed the same twice, then gives the file to share.
    func testMakeTheBackupNeedsTwelveMatchingCharacters() throws {
        launch(.sharing)
        openBackUp()
        let create = element("backup.create")
        XCTAssertEqual(element("backup.rule").label, "At least 12 characters. Tether can't recover it if it's lost.")
        XCTAssertFalse(create.isEnabled, "nothing typed")
        type("eleven char", into: "backup.passphrase")
        type("eleven char", into: "backup.again")
        XCTAssertFalse(create.isEnabled, "11 characters")
        type("twelve chars", into: "backup.passphrase")
        XCTAssertTrue(element("backup.mismatch").waitForExistence(timeout: 3), "no mismatch line")
        XCTAssertEqual(element("backup.mismatch").label, "The two don't match.")
        XCTAssertFalse(create.isEnabled, "different")
        type("twelve chars", into: "backup.again")
        waitUntilGone(element("backup.mismatch"))
        XCTAssertTrue(create.isEnabled, "12 matching")
        try audit()
        // Above the keyboard: the boxed fields push it down to where the keyboard is on a 6.3" iPhone.
        reveal(create).tap()
        XCTAssertTrue(element("backup.ready").waitForExistence(timeout: 10), "no Backup ready")
        let name = element("backup.file").label
        XCTAssertTrue(name.hasPrefix("Tether backup 20") && name.hasSuffix(".tetherbackup"), name)
        XCTAssertEqual(element("backup.contents").label, "2 devices and your settings.")
        XCTAssertEqual(element("backup.private").label, "Keep it private. Anyone with the file and the passphrase can pose as Tether.")
        XCTAssertFalse(element("backup.passphrase").exists, "the passphrase is gone")
        try audit()
    }

    /// Save or share opens the share sheet with the file.
    func testSaveOrShareOpensTheShareSheet() {
        launch(.sharing)
        openBackUp()
        type("twelve chars", into: "backup.passphrase")
        type("twelve chars", into: "backup.again")
        reveal(element("backup.create")).tap()
        XCTAssertTrue(element("backup.share").waitForExistence(timeout: 10))
        element("backup.share").tap()
        let sheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "no share sheet:\n\(app.debugDescription)")
    }

    /// At an accessibility text size the sheet's words wrap and stay whole, and the button still works.
    func testBackUpAtALargeTextSize() {
        launch(.sharing, arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        reveal(element("settings.open"), maxSwipes: 30).tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        reveal(element("backup.make"), maxSwipes: 30).tap()
        XCTAssertTrue(app.navigationBars["Back up"].waitForExistence(timeout: 5))
        type("twelve chars", into: "backup.passphrase")
        type("twelve chars", into: "backup.again")
        reveal(element("backup.create"), maxSwipes: 30).tap()
        // The words: on iOS 26.5 the checkmark carries the id too, comes first, and isn't hittable there.
        XCTAssertEqual(reveal(app.staticTexts["backup.ready"], maxSwipes: 30).label, "Backup ready")
    }
}

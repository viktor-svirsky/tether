import XCTest

/// Settings > Diagnostics (#256): the server's counters, a tap that copies one, and Copy all (L5).
/// What each row says, and what Copy all copies, is covered by the unit tests (DiagnosticsTests,
/// DiagnosticsCopyAllTests), and the counters by Go's.
final class SettingsDiagnosticsTests: TetherUITestCase {
    /// "Copied" shows for a minute, not 2 s: under load a check after the menu closes can come later
    /// than that, and miss it.
    private func openDiagnostics(_ scenario: Scenario = .sharing) {
        launch(scenario, arguments: ["-copiedToast.shownFor", "60"])
        openSettings()
        reveal(element("settings.diagnostics")).tap()
        XCTAssertTrue(app.navigationBars["Diagnostics"].waitForExistence(timeout: 5), "Diagnostics did not open")
    }

    /// A row's label without the zero-width spaces AddressText puts after each ":".
    private func plain(_ id: String) -> String {
        label(of: id).replacingOccurrences(of: "\u{200B}", with: "")
    }

    /// The demo's counters: the iPad's traffic, and one connection the iPhone couldn't make.
    func testDiagnosticsShowsTheServersCounters() throws {
        openDiagnostics()
        XCTAssertTrue(plain("diagnostics.listening").contains("172.20.10.1:51820"))
        XCTAssertTrue(label(of: "diagnostics.udpIn").contains("1,250"))
        XCTAssertTrue(plain("diagnostics.udpFrom").contains("172.20.10.2:52345"))
        XCTAssertTrue(sectionHeader("WireGuard port").exists)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "settings-diagnostics"
        shot.lifetime = .keepAlways
        add(shot)
        try audit()
        reveal(element("diagnostics.lastError"))
        XCTAssertTrue(plain("diagnostics.lastError").contains("TCP to 203.0.113.9:443: connect: connection refused"))
    }

    /// A tap copies the row's value, and the screen says so.
    func testATapCopiesAValue() {
        openDiagnostics()
        reveal(element("diagnostics.udpFrom")).tap()
        XCTAssertEqual(label(of: "diagnostics.copied"), "Copied")
    }

    /// Copy all is the first row, and says Copied the same way.
    func testCopyAllIsTheFirstRow() {
        openDiagnostics()
        let all = element("diagnostics.copyAll")
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        XCTAssertTrue(all.label.contains("Copy all"), all.label)
        XCTAssertLessThan(all.frame.maxY, element("diagnostics.listening").frame.minY, "above the counters")
        XCTAssertTrue(reveal(element("diagnostics.portFooter")).label.hasSuffix("Tap a row to copy its value, or Copy all for a bug report."))
        reveal(all).tap()
        XCTAssertEqual(label(of: "diagnostics.copied"), "Copied")
    }

    /// A long press has Copy too, the way iOS copies elsewhere.
    func testALongPressOffersCopy() {
        openDiagnostics()
        reveal(element("diagnostics.udpFrom")).press(forDuration: 1)
        let copy = app.buttons["Copy"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5), "no Copy in the menu")
        copy.tap()
        XCTAssertEqual(label(of: "diagnostics.copied"), "Copied")
    }

    /// Not sharing, the screen says there's nothing to count, not that a device sends nothing.
    func testNotSharingSaysThereIsNothingToCount() {
        openDiagnostics(.waiting)
        XCTAssertEqual(reveal(element("diagnostics.portFooter")).label, "Tether isn't sharing, so there's nothing to count. Start sharing, then come back.")
    }
}

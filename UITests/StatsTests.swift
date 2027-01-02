import XCTest

/// Anonymous stats (#431): Home's note, the switch in Settings and the Stats screen. What a row
/// holds, the queue and the sending are covered by the unit tests (StatsTests, StatsSenderTests).
final class StatsTests: TetherUITestCase {
    /// The note shows with its three links, What's sent opens the Stats screen with the rows waiting,
    /// one of each kind, and the note stays until Got it.
    func testTheNoteOpensWhatsSentAndGoesWithGotIt() throws {
        launch(.stats)
        let note = element("note.stats")
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertEqual(note.label, Copy.statsNote)
        for link in ["note.stats.whatsSent", "note.stats.turnOff", "note.stats.gotIt"] {
            XCTAssertTrue(reveal(element(link)).isHittable, link)
        }
        reveal(element("note.stats.whatsSent")).tap()
        XCTAssertTrue(app.navigationBars[Copy.statsTitle].waitForExistence(timeout: 5), "the Stats screen did not open")
        XCTAssertTrue(label(of: "stats.row.0").hasPrefix("Day's exits"), label(of: "stats.row.0"))
        XCTAssertTrue(label(of: "stats.row.1").hasPrefix("Crash"), label(of: "stats.row.1"))
        XCTAssertTrue(label(of: "stats.row.1").contains("Tether 1.15 · iOS 26 · iPhone17"), label(of: "stats.row.1"))
        let day = reveal(element("stats.row.2")).label
        XCTAssertTrue(day.hasPrefix("Day row") && day.contains("2 devices set up"), day)
        let session = reveal(element("stats.row.3")).label
        XCTAssertTrue(session.hasPrefix("Sharing session"), session)
        XCTAssertTrue(session.contains("30 min to 2 h · 2 devices · stopped: hotspot off · 1 drop · DNS: Cloudflare"), session)
        // Contrast reads the pixels, so the full audit is for the screen as it opens. Further down,
        // under the bar's edge, only the structure is checked (see `audit`).
        try audit()
        XCTAssertTrue(reveal(element("stats.nowhere")).exists, "a demo has nowhere to send")
        try audit(types: structuralAudit)
        element("stats.done").tap()
        waitUntilGone(app.navigationBars[Copy.statsTitle])
        XCTAssertTrue(element("note.stats").exists, "What's sent keeps the note")
        reveal(element("note.stats.gotIt")).tap()
        waitUntilGone(element("note.stats"))
    }

    /// Turn off on the note turns the switch off, and the note goes.
    func testTurnOffOnTheNoteTurnsTheSwitchOff() {
        launch(.stats)
        reveal(element("note.stats.turnOff")).tap()
        waitUntilGone(element("note.stats"))
        // On a small iPhone finding the note scrolled the button away.
        for _ in 0..<6 where !element("settings.open").exists { scroll(by: -400) }
        reveal(element("settings.open"))
        openSettings()
        XCTAssertEqual(value(of: reveal(element("settings.stats"))), "0")
        XCTAssertTrue(label(of: "settings.statsScreen").contains("Off"), label(of: "settings.statsScreen"))
    }

    /// Only the demo that asks for it shows the note: a demo has nowhere to send.
    func testOtherDemosShowNoNote() {
        launch(.sharing)
        XCTAssertFalse(element("note.stats").exists)
    }

    /// The switch sits after Diagnostics, on, with What's sent under it. Off empties Waiting to send.
    func testTheSwitchInSettingsAndTheStatsScreen() throws {
        launch(.stats)
        openSettings()
        let toggle = reveal(element("settings.stats"))
        XCTAssertTrue(toggle.label.contains(Copy.statsSetting), toggle.label)
        XCTAssertEqual(value(of: toggle), "1")
        XCTAssertLessThan(reveal(element("settings.diagnostics")).frame.maxY, reveal(element("settings.stats")).frame.minY + 1, "under Diagnostics")
        let row = reveal(element("settings.statsScreen"))
        XCTAssertTrue(row.label.contains("Never"), row.label)
        row.tap()
        XCTAssertTrue(app.navigationBars[Copy.statsTitle].waitForExistence(timeout: 5))
        XCTAssertTrue(element("stats.row.0").exists)
        flip(element("stats.toggle"))
        XCTAssertEqual(label(of: "stats.off"), Copy.statsOffQueue)
        XCTAssertFalse(element("stats.row.0").exists, "what was waiting was deleted")
    }

    /// Show the data as sent shows the JSON the next request carries.
    func testShowTheDataAsSent() throws {
        launch(.stats)
        reveal(element("note.stats.whatsSent")).tap()
        XCTAssertTrue(app.navigationBars[Copy.statsTitle].waitForExistence(timeout: 5))
        XCTAssertFalse(element("stats.data").exists, "hidden at first")
        try audit()
        flip(element("stats.showData"))
        let data = reveal(element("stats.data"))
        let json = value(of: data)
        XCTAssertTrue(json.hasPrefix(#"{"rows":[{"#), json)
        XCTAssertTrue(json.contains(#""type":"diagnostic""#), json)
        XCTAssertTrue(json.contains(#""type":"daily_exits""#), json)
        XCTAssertTrue(json.contains(#""type":"session""#), json)
        XCTAssertTrue(json.contains(#""type":"day""#), json)
        XCTAssertEqual(reveal(element("stats.never")).label, Copy.statsNever)
        // Scrolled: the data's box and what's under it, without contrast (see `audit`).
        try audit(types: structuralAudit)
    }
}

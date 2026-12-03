import XCTest
@testable import TetherCore

/// What a device's screen says about its link to this iPhone (#378), see `LinkQuality`.
final class LinkQualityTests: XCTestCase {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()
    private let us = Locale(identifier: "en_US")
    /// 6:01 PM in New York.
    private var at: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 17, hour: 18, minute: 1))! }

    private func rows(_ link: LinkQuality) -> [String] { link.rows.map { "\($0.label): \($0.value)" } }
    private func footer(_ link: LinkQuality) -> String? {
        link.footer(name: "iPad", calendar: calendar, locale: us)?
            .replacingOccurrences(of: "\u{202F}", with: " ") // the narrow space some versions put before PM
    }

    func testAnsweredPingsShowPingJitterAndLoss() {
        let link = LinkQuality(sent: 20, got: 19, ping: 4.2, jitter: 1.4, at: at)
        XCTAssertEqual(rows(link), ["Ping: 4 ms", "Jitter: 1 ms", "Lost: 1 of 20"])
        XCTAssertEqual(footer(link), "20 pings over the hotspot at 6:01 PM.")
    }

    /// The first series on this screen: nothing to show yet but that it measures.
    func testTheFirstSeriesSaysMeasuring() {
        let link = LinkQuality(measuring: true)
        XCTAssertEqual(rows(link), ["Ping: Measuring"])
        XCTAssertEqual(footer(link), "Measuring with 20 pings over the hotspot.")
    }

    /// A later series keeps the last numbers while it runs.
    func testALaterSeriesKeepsTheLastNumbers() {
        let link = LinkQuality(measuring: true, sent: 20, got: 20, ping: 12, jitter: 3, at: at)
        XCTAssertEqual(rows(link), ["Ping: 12 ms", "Jitter: 3 ms", "Lost: 0 of 20"])
        XCTAssertEqual(footer(link), "Measuring with 20 pings over the hotspot.")
    }

    /// No ping answered, but its connections measured a round trip: that, with loss not measured.
    func testADeviceThatDoesntAnswerPingsShowsItsConnectionsRoundTrip() {
        let link = LinkQuality(sent: 20, got: 0, tcpPing: 7.6, tcpJitter: 2.2, at: at)
        XCTAssertEqual(rows(link), ["Ping: 8 ms", "Jitter: 2 ms", "Lost: Not measured"])
        XCTAssertEqual(footer(link), "iPad didn't answer 20 pings, so these are from its connections at 6:01 PM. Loss isn't measured then.")
    }

    /// No reply and no connection to measure: it says so, and that it may be the device's choice.
    func testNoReplyAtAllSaysSomeDevicesDontAnswer() {
        let link = LinkQuality(sent: 20, got: 0, at: at)
        XCTAssertEqual(rows(link), ["Ping: No reply"])
        XCTAssertEqual(footer(link), "iPad didn't answer 20 pings at 6:01 PM. Some devices don't answer pings, so this alone doesn't mean the link is down.")
    }

    /// Before any series, and with none running.
    func testNothingMeasuredYet() {
        XCTAssertEqual(rows(LinkQuality()), ["Ping: Not measured yet"])
        XCTAssertNil(footer(LinkQuality()))
    }
}

import XCTest
@testable import TetherCore

/// The chart of what a device used each day, on its screen (#348): which days it has, its bars, the day
/// a tap picks, and its words. The history it reads is in UsageHistoryTests.
@MainActor
final class UsageDaysTests: XCTestCase {
    private let newYork = TimeZone(identifier: "America/New_York")!
    private let ipad = UUID(), mac = UUID()
    private var us: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        return calendar
    }
    private let english = Locale(identifier: "en_US")

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func t(_ up: UInt64, _ down: UInt64) -> TrafficTotals { TrafficTotals(bytesUp: up, bytesDown: down) }

    /// The iPad's chart on November 10, with these uses at noon on their days.
    private func chart(_ used: [(day: String, used: TrafficTotals)], now: String = "2026-11-10T12:00:00-05:00") -> UsageDays {
        let store = UsageHistoryStore(url: nil)
        for (day, used) in used { store.add(used, to: ipad, name: "iPad", at: date("\(day)T12:00:00-05:00"), in: newYork) }
        return UsageDays(store.history!, of: ipad, at: date(now), in: newYork)
    }

    // MARK: The days

    /// 31 days, today last, so the longest month fits, with the days it used nothing in their places.
    func testItHasTheLast31DaysWithTheEmptyOnes() {
        let chart = chart([("2026-10-10", t(9, 9)), ("2026-10-11", t(1, 10)), ("2026-11-08", t(2, 20)), ("2026-11-10", t(3, 30))])
        XCTAssertEqual(chart.days.count, 31)
        XCTAssertEqual(chart.days.first?.day, "2026-10-11", "October 10 is one too many")
        XCTAssertEqual(chart.days.last?.day, "2026-11-10")
        XCTAssertEqual(chart.days.map(\.day), chart.days.map(\.day).sorted())
        XCTAssertEqual(Set(chart.days.map(\.day)).count, 31, "each once, also over the day the clocks change")
        XCTAssertEqual(chart.days.filter { $0.used.total > 0 }.map(\.used), [t(1, 10), t(2, 20), t(3, 30)])
        XCTAssertEqual(chart.days[29].used, t(0, 0), "November 9")
        XCTAssertFalse(chart.isEmpty)
    }

    /// The day where the iPhone is, as the history files it, late in the evening and on a day of 23 hours.
    func testTodayIsTheLocalDay() {
        XCTAssertEqual(chart([], now: "2026-11-10T23:59:59-05:00").days.last?.day, "2026-11-10")
        XCTAssertEqual(chart([], now: "2026-11-11T00:00:00-05:00").days.last?.day, "2026-11-11")
        let spring = chart([], now: "2026-03-09T00:30:00-04:00").days.map(\.day)
        XCTAssertEqual(spring.suffix(3), ["2026-03-07", "2026-03-08", "2026-03-09"])
    }

    /// The same all day, so the screen isn't drawn again each second for nothing.
    func testItsTheSameAllDay() {
        XCTAssertEqual(chart([], now: "2026-11-10T00:00:00-05:00"), chart([], now: "2026-11-10T23:00:00-05:00"))
    }

    /// Never used, used only before the 31 days, and not another device's days.
    func testWithNothingToShowItSaysWhy() {
        let never = chart([])
        XCTAssertTrue(never.isEmpty)
        XCTAssertEqual(never.emptyText, "No days yet. Each day it uses Tether from now on shows here.")
        let before = chart([("2026-09-01", t(1, 1))])
        XCTAssertTrue(before.isEmpty)
        XCTAssertEqual(before.emptyText, "Nothing used in the last 31 days.")
        let store = UsageHistoryStore(url: nil)
        store.add(t(1, 1), to: mac, name: "iPad", at: date("2026-11-10T12:00:00-05:00"), in: newYork)
        XCTAssertTrue(UsageDays(store.history!, of: ipad, at: date("2026-11-10T12:00:00-05:00"), in: newYork).isEmpty)
    }

    // MARK: The bars

    /// The biggest day fills the height, the others by their share, each at its place with a gap to
    /// the next, standing on the bottom: down first and up on it, with a gap between the two.
    func testTheBarsShareOneScaleFromTheBottom() throws {
        let bars = chart([("2026-10-11", t(50, 150)), ("2026-11-10", t(0, 400))]).bars(in: CGSize(width: 310, height: 100))
        XCTAssertEqual(bars.count, 31)
        let today = bars[30], first = bars[0]
        XCTAssertEqual(today.down, CGRect(x: 301.5, y: 0, width: 7, height: 100))
        XCTAssertEqual(today.up, .zero)
        XCTAssertEqual(first.down.minX, 1.5, accuracy: 0.001)
        XCTAssertEqual(first.down.maxY, 100, accuracy: 0.001)
        XCTAssertEqual(first.down.height, 37.5, accuracy: 0.001, "150 of 400")
        XCTAssertEqual(first.up.minY, 50, accuracy: 0.001, "the two together, 200 of 400")
        XCTAssertEqual(first.down.minY - first.up.maxY, UsageDays.gap, accuracy: 0.001)
        XCTAssertEqual(bars[1].down, .zero, "nothing used, no bar")
        XCTAssertEqual(bars[1].up, .zero)
    }

    /// A day it was used never looks like one it wasn't, and an up too thin to draw leaves the bar its height.
    func testASmallDayStillShows() {
        let bars = chart([("2026-11-08", t(1, 0)), ("2026-11-09", t(1, 1)), ("2026-11-10", t(1_000, 999_000))]).bars(in: CGSize(width: 310, height: 100))
        XCTAssertEqual(bars[28].up.height, UsageDays.leastHeight, accuracy: 0.001, "only up, one byte")
        XCTAssertEqual(bars[28].up.maxY, 100, accuracy: 0.001)
        XCTAssertEqual(bars[29].down.height, UsageDays.leastHeight, accuracy: 0.001)
        XCTAssertEqual(bars[30].down.height, 100, accuracy: 0.001)
        XCTAssertEqual(bars[30].up, .zero)
        for bar in bars + chart([]).bars(in: CGSize(width: 310, height: 100)) + chart([("2026-11-10", t(.max, .max))]).bars(in: .zero) {
            XCTAssertTrue([bar.down, bar.up].allSatisfy { $0.origin.x.isFinite && $0.origin.y.isFinite && $0.height >= 0 }, "\(bar)")
        }
    }

    /// Too short for both and the gap, a bar is all in the colour of what there was more of.
    func testAShortBarShowsWhatThereWasMoreOf() {
        let bars = chart([("2026-11-07", t(100_000_000, 1)), ("2026-11-08", t(2, 1)), ("2026-11-09", t(1, 2)), ("2026-11-10", t(0, 10_000_000_000))])
            .bars(in: CGSize(width: 310, height: 104))
        for index in [27, 28] {
            XCTAssertEqual(bars[index].up.height, UsageDays.leastHeight, accuracy: 0.001, "mostly up")
            XCTAssertEqual(bars[index].up.maxY, 104, accuracy: 0.001)
            XCTAssertEqual(bars[index].down, .zero)
        }
        XCTAssertEqual(bars[29].down.height, UsageDays.leastHeight, accuracy: 0.001, "mostly down")
        XCTAssertEqual(bars[29].up, .zero)
    }

    // MARK: The day picked

    func testATapPicksTheDayUnderIt() {
        let chart = chart([])
        XCTAssertEqual(chart.day(at: 0, width: 310), "2026-10-11")
        XCTAssertEqual(chart.day(at: 9.9, width: 310), "2026-10-11")
        XCTAssertEqual(chart.day(at: 10.1, width: 310), "2026-10-12")
        XCTAssertEqual(chart.day(at: 310, width: 310), "2026-11-10")
        XCTAssertEqual(chart.day(at: -5, width: 310), "2026-10-11")
        XCTAssertEqual(chart.day(at: 5, width: 0), "2026-11-10", "not laid out yet")
    }

    /// Today until one is picked, and again once the picked one is too old to show.
    func testThePickedDayIsTodayUntilOneIsPicked() {
        let chart = chart([])
        XCTAssertEqual(chart.index(of: nil), 30)
        XCTAssertEqual(chart.index(of: "2026-11-08"), 28)
        XCTAssertEqual(chart.index(of: "2026-10-01"), 30)
    }

    /// VoiceOver's swipes up and down go a day at a time and stop at the ends.
    func testStepsGoADayAtATimeAndStopAtTheEnds() {
        let chart = chart([])
        XCTAssertEqual(chart.day(-1, from: nil), "2026-11-09")
        XCTAssertEqual(chart.day(-1, from: "2026-11-01"), "2026-10-31")
        XCTAssertEqual(chart.day(1, from: "2026-10-31"), "2026-11-01")
        XCTAssertEqual(chart.day(1, from: nil), "2026-11-10")
        XCTAssertEqual(chart.day(-1, from: "2026-10-11"), "2026-10-11")
    }

    // MARK: Words

    func testItsWords() {
        let chart = chart([("2026-10-12", t(20_000_000, 400_000_000)), ("2026-11-10", t(0, 1_000_000))])
        XCTAssertEqual(chart.title(30, calendar: us, locale: english), "Today")
        XCTAssertEqual(chart.title(29, calendar: us, locale: english), "Yesterday")
        XCTAssertEqual(chart.title(1, calendar: us, locale: english), "October 12")
        XCTAssertEqual(chart.spoken(1, calendar: us, locale: english), "October 12, 420 MB, 400 MB down, 20 MB up")
        XCTAssertEqual(chart.spoken(29, calendar: us, locale: english), "Yesterday, nothing used")
        XCTAssertEqual(chart.start(calendar: us, locale: english), "Oct 11")
        XCTAssertEqual(chart.start(calendar: us, locale: Locale(identifier: "en_GB")), "11 Oct")
        XCTAssertEqual(chart.peak, 420_000_000)
        XCTAssertEqual(chart.summary(calendar: us, locale: english), "421 MB in 31 days. Most on October 12, 420 MB.")
        XCTAssertEqual(self.chart([("2026-11-10", t(0, 5_000_000))]).summary(calendar: us, locale: english), "5 MB in 31 days. Most today, 5 MB.")
    }

    // MARK: In the session

    /// A day's use shows as it's read, with the hotspot's traffic, and the proxy has a chart of its own.
    func testTheSessionHasEachDevicesDays() throws {
        let session = DemoState(.proxy).makeSession()
        let ipad = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "iPad" }), pc = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "Windows PC" })
        let days = try XCTUnwrap(session.usageDays(of: ipad.id))
        XCTAssertEqual(days.days.last?.day, "2026-10-17", "the session's clock")
        XCTAssertEqual(days.days.last?.used, t(20_000_000, 600_000_000))
        XCTAssertTrue(try XCTUnwrap(session.usageDays(of: pc.id)).isEmpty)
        let proxy = try XCTUnwrap(session.usageDays(of: try XCTUnwrap(session.proxy?.id)))
        XCTAssertEqual(proxy.days.last?.used.total, 85_000_000)
    }

    /// The days of a file that can't be read aren't shown as none.
    func testAnUnreadableHistoryIsNotAnEmptyOne() throws {
        _ = DemoState(.sharing).settingsDefaults() // empty, as at a launch: another test's restore moves the reset day
        let session = DemoState(.historyUnreadable).makeSession()
        let ipad = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "iPad" })
        XCTAssertNil(session.usageDays(of: ipad.id))
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, t(120_000_000, 3_000_000_000), "the month is kept apart")
    }
}

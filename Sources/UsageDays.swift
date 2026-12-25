import CoreGraphics
import Foundation

/// The chart of what one device used each day (#348), on its screen and the proxy's: the last 31 days
/// of `UsageHistory`, so the longest billing month fits, its bars, and its words. No SwiftUI here, so
/// `swift test` checks it on the Mac. `UsageDaysSection` draws it.
struct UsageDays: Equatable {
    struct Day: Equatable {
        /// "yyyy-MM-dd", as `UsageHistory` has it.
        let day: String
        /// Its start where the iPhone is, for its words.
        let start: Date
        /// Nothing on a day the history has no row for.
        let used: TrafficTotals
    }

    /// One day's bar in the plot, y down: what it downloaded from the bottom, what it uploaded on top of
    /// that. Empty rectangles for what there's nothing of.
    struct Bar: Equatable {
        var down = CGRect.zero
        var up = CGRect.zero
    }

    static let shown = 31
    /// Between a bar's two parts, in points.
    static let gap: CGFloat = 1.5
    /// A day it was used at all is at least this tall.
    static let leastHeight: CGFloat = 2
    /// How much of a day's place its bar takes.
    private static let barWidth: CGFloat = 0.7

    /// Oldest first, today last.
    let days: [Day]
    /// It has days, only none in the last 31.
    private let usedBefore: Bool

    init(_ history: UsageHistory, of id: UUID, at now: Date, in timeZone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: now)
        let rows = history.days(of: id)
        let used = Dictionary(rows.map { ($0.day, $0.used) }) { $1 }
        days = (0..<Self.shown).reversed().map { ago in
            let day = Stats.day(today, in: timeZone, adding: -ago)
            return Day(day: day, start: calendar.date(byAdding: .day, value: -ago, to: today) ?? today, used: used[day] ?? TrafficTotals())
        }
        usedBefore = !rows.isEmpty
    }

    var isEmpty: Bool { peak == 0 }
    /// The most it used on one of the days, both ways: the top of the chart.
    var peak: UInt64 { days.map(\.used.total).max() ?? 0 }

    // MARK: The bars

    /// Each day's bar, `days`' order from the left edge to the right one.
    func bars(in size: CGSize) -> [Bar] {
        let place = size.width / CGFloat(days.count), top = Double(max(peak, 1))
        return days.enumerated().map { index, day in
            let total = day.used.total
            guard total > 0 else { return Bar() }
            let height = min(size.height, max(Self.leastHeight, size.height * CGFloat(Double(total) / top)))
            let x = (CGFloat(index) + (1 - Self.barWidth) / 2) * place, width = place * Self.barWidth
            func part(from bottom: CGFloat, to top: CGFloat) -> CGRect {
                CGRect(x: x, y: size.height - top, width: width, height: top - bottom)
            }
            // An upload too thin to see over the gap leaves the bar whole, in the colour of what there was
            // more of: its height is what counts.
            let down = height * CGFloat(Double(day.used.bytesDown) / Double(total))
            guard day.used.bytesDown > 0, height - down >= Self.gap + 1 else {
                let whole = part(from: 0, to: height)
                return day.used.bytesUp > day.used.bytesDown ? Bar(up: whole) : Bar(down: whole)
            }
            return Bar(down: part(from: 0, to: down), up: part(from: down + Self.gap, to: height))
        }
    }

    // MARK: The day picked

    /// The day whose place in the plot has `x`, the nearest one past an end.
    func day(at x: CGFloat, width: CGFloat) -> String? {
        guard width > 0 else { return days.last?.day }
        return days[min(max(Int(x / width * CGFloat(days.count)), 0), days.count - 1)].day
    }

    /// Where the picked day is: today with none picked, or once it's too old to show.
    func index(of picked: String?) -> Int {
        days.firstIndex { $0.day == picked } ?? days.count - 1
    }

    /// The day `steps` after the picked one, or before it, and no further than the ends.
    func day(_ steps: Int, from picked: String?) -> String {
        days[min(max(index(of: picked) + steps, 0), days.count - 1)].day
    }

    // MARK: Words

    /// Instead of the chart while there's nothing on it. Tether counted by month alone at first, so a
    /// device can have used data this month and have no days yet.
    var emptyText: String {
        usedBefore ? String(localized: "Nothing used in the last \(Self.shown) days.", bundle: Copy.bundle) : String(localized: "No days yet. Each day it uses Tether from now on shows here.", bundle: Copy.bundle)
    }

    static var title: String { String(localized: "Data per day", bundle: Copy.bundle) }
    static var unreadable: String { String(localized: "Tether can't read the days it saved right now. It tries again by itself.", bundle: Copy.bundle) }
    /// What VoiceOver calls the chart.
    static var label: String { String(localized: "Data per day, last \(shown) days", bundle: Copy.bundle) }

    /// "Today", "Yesterday" or "October 12".
    func title(_ index: Int, calendar: Calendar, locale: Locale = .current) -> String {
        switch days.count - 1 - index {
        case 0: String(localized: "Today", bundle: Copy.bundle)
        case 1: String(localized: "Yesterday", bundle: Copy.bundle)
        default: LimitAlert.day(days[index].start, calendar: calendar, locale: locale)
        }
    }

    /// The first day, at the chart's left end: "Oct 11".
    func start(calendar: Calendar, locale: Locale = .current) -> String {
        days.first.map { Format.short($0.start, calendar: calendar, locale: locale) } ?? ""
    }

    /// A day as VoiceOver reads it: "October 12, 420 MB, 400 MB down, 20 MB up".
    func spoken(_ index: Int, calendar: Calendar, locale: Locale = .current) -> String {
        let title = title(index, calendar: calendar, locale: locale), used = days[index].used
        guard used.total > 0 else { return String(localized: "\(title), nothing used", bundle: Copy.bundle) }
        return String(localized: "\(title), \(Format.bytes(used.total)), \(Format.bytes(used.bytesDown)) down, \(Format.bytes(used.bytesUp)) up", bundle: Copy.bundle)
    }

    /// The whole chart in words, for VoiceOver's chart details.
    func summary(calendar: Calendar, locale: Locale = .current) -> String {
        var all = TrafficTotals()
        for day in days { all += day.used }
        let most = days.lastIndex { $0.used.total == peak } ?? days.count - 1
        let total = Format.bytes(all.total), top = Format.bytes(peak)
        return switch days.count - 1 - most {
        case 0: String(localized: "\(total) in \(Self.shown) days. Most today, \(top).", bundle: Copy.bundle)
        case 1: String(localized: "\(total) in \(Self.shown) days. Most yesterday, \(top).", bundle: Copy.bundle)
        default: String(localized: "\(total) in \(Self.shown) days. Most on \(title(most, calendar: calendar, locale: locale)), \(top).", bundle: Copy.bundle)
        }
    }
}

import Foundation

/// Byte counts, speeds and times as text.
enum Format {
    /// The Devices section's line for the devices on the hotspot not using Tether (#109), with what to
    /// do (L2): their addresses in brackets, or only how many once there are more than two, so it stays short.
    static func notUsingTether(_ addresses: [String], bundle: Bundle = Copy.bundle) -> String {
        let count = addresses.count
        guard count <= 2 else {
            return String(localized: "\(count) devices on the hotspot aren't using Tether. Set them up.", bundle: bundle)
        }
        let list = addresses.joined(separator: ", ")
        return String(localized: "\(count) devices on the hotspot aren't using Tether (\(list)). Set them up.", bundle: bundle)
    }

    /// "0 bytes" for nothing, not "Zero KB", so a column of numbers stays numbers.
    static func bytes(_ n: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: Int64(clamping: n))
    }

    /// Bits per second in the unit a person expects on a speed test. With the region's decimal
    /// separator, like `bytes`, since `String(format:)` always prints a dot (#177).
    static func speed(_ bps: Double, locale: Locale = .current) -> String {
        let speed = speedParts(bps, locale: locale)
        return "\(speed.number) \(speed.unit)"
    }

    /// `speed` as its number and its unit, for a screen that draws the two apart.
    static func speedParts(_ bps: Double, locale: Locale = .current) -> (number: String, unit: String) {
        func number(_ value: Double, digits: Int) -> String {
            value.formatted(.number.precision(.fractionLength(digits)).locale(locale))
        }
        return switch bps {
        case 1e6...: (number(bps / 1e6, digits: 1), String(localized: "Mbit/s", bundle: Copy.bundle))
        case 1e3...: (number(bps / 1e3, digits: 0), String(localized: "kbit/s", bundle: Copy.bundle))
        default: (number(bps, digits: 0), String(localized: "bit/s", bundle: Copy.bundle))
        }
    }

    /// Where the running count of a device's data starts (#187).
    enum Period: Equatable {
        case thisMonth
        /// Since a day, short, as the region writes it.
        case since(String)

        /// On its own, over a number.
        var label: String {
            switch self {
            case .thisMonth: String(localized: "this month", bundle: Copy.bundle)
            case let .since(day): String(localized: "since \(day)", bundle: Copy.bundle)
            }
        }
    }

    /// How every screen and notice names the running count of a device's data (#187): "this month"
    /// when it runs from a 1st to the next, else "since Nov 15", the day it started, short, as the
    /// region writes it. A period after a changed reset day isn't a month, even on the 1st.
    static func period(_ period: DateInterval, calendar: Calendar, locale: Locale = .current) -> Period {
        isMonth(period, calendar: calendar) ? .thisMonth : .since(short(period.start, calendar: calendar, locale: locale))
    }

    /// The device screen's row for the period before the running one (#187): "Last month", or its
    /// first and last days, like "Oct 15 to Nov 14".
    static func lastPeriod(_ period: DateInterval, calendar: Calendar, locale: Locale = .current) -> String {
        if isMonth(period, calendar: calendar) { return String(localized: "Last month", bundle: Copy.bundle) }
        let lastDay = calendar.date(byAdding: .day, value: -1, to: period.end) ?? period.end
        let first = short(period.start, calendar: calendar, locale: locale), last = short(lastDay, calendar: calendar, locale: locale)
        return String(localized: "\(first) to \(last)", bundle: Copy.bundle)
    }

    /// "3.12 GB this month".
    static func amount(_ used: UInt64, _ period: Period) -> String {
        switch period {
        case .thisMonth: String(localized: "\(bytes(used)) this month", bundle: Copy.bundle)
        case let .since(day): String(localized: "\(bytes(used)) since \(day)", bundle: Copy.bundle)
        }
    }

    /// "3.12 GB of 10 GB this month".
    static func amount(_ used: UInt64, of limit: UInt64, _ period: Period) -> String {
        switch period {
        case .thisMonth: String(localized: "\(bytes(used)) of \(bytes(limit)) this month", bundle: Copy.bundle)
        case let .since(day): String(localized: "\(bytes(used)) of \(bytes(limit)) since \(day)", bundle: Copy.bundle)
        }
    }

    /// A device's row and its screen (#73): "3.12 GB this month", or "Not used this month" rather
    /// than "0 bytes this month", and "Nothing used since Nov 15". `period` is from `period(_:calendar:locale:)`.
    /// With a limit, the row says it too (M2): "3.12 GB of 10 GB this month".
    static func used(_ used: UInt64, _ period: Period, limit: UInt64? = nil) -> String {
        if used > 0 { return limit.map { amount(used, of: $0, period) } ?? amount(used, period) }
        return switch period {
        case .thisMonth: String(localized: "Not used this month", bundle: Copy.bundle)
        case let .since(day): String(localized: "Nothing used since \(day)", bundle: Copy.bundle)
        }
    }

    /// From a 1st to the next. By days, not times: where a clock change skips midnight, the 1st
    /// starts at 1 AM.
    private static func isMonth(_ period: DateInterval, calendar: Calendar) -> Bool {
        let from = calendar.dateComponents([.year, .month, .day], from: period.start)
        let to = calendar.dateComponents([.year, .month, .day], from: period.end)
        guard from.day == 1, to.day == 1, let next = calendar.date(byAdding: .month, value: 1, to: period.start) else { return false }
        return calendar.dateComponents([.year, .month], from: next) == calendar.dateComponents([.year, .month], from: period.end)
    }

    /// "Nov 15" in the US, "15 Nov" in the UK.
    static func short(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).month(.abbreviated).day())
    }

    /// When a timed pause ends (#312): "3:45 PM" today, "tomorrow, 6:00 AM", or "Nov 15, 6:00 AM".
    static func until(_ date: Date, now: Date, calendar: Calendar, locale: Locale = .current) -> String {
        let time = time(date, calendar: calendar, locale: locale)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return String(localized: "tomorrow, \(time)", bundle: Copy.bundle)
        }
        let day = short(date, calendar: calendar, locale: locale)
        return String(localized: "\(day), \(time)", bundle: Copy.bundle)
    }

    /// The day something happened, for a sentence with its time, see `lastConnected` and `LastStop`.
    enum Day: Equatable {
        case today, yesterday
        /// "October 3", with the year only for another year.
        case on(String)

        init(_ date: Date, now: Date, calendar: Calendar, locale: Locale) {
            if calendar.isDate(date, inSameDayAs: now) {
                self = .today
            } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
                self = .yesterday
            } else if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
                self = .on(LimitAlert.day(date, calendar: calendar, locale: locale))
            } else {
                self = .on(date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).day().month(.wide).year()))
            }
        }
    }

    static func time(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
    }

    /// When a device last connected (#73): "Today at 4:00 PM", "Yesterday at ...", "October 3 at
    /// ...". A time, not "2 hours ago", so the screen doesn't have to tick to stay right.
    static func lastConnected(_ date: Date?, now: Date, calendar: Calendar, locale: Locale = .current) -> String {
        guard let date else { return String(localized: "Never", bundle: Copy.bundle) }
        let time = time(date, calendar: calendar, locale: locale)
        return switch Day(date, now: now, calendar: calendar, locale: locale) {
        case .today: String(localized: "Today at \(time)", bundle: Copy.bundle)
        case .yesterday: String(localized: "Yesterday at \(time)", bundle: Copy.bundle)
        case let .on(day): String(localized: "\(day) at \(time)", bundle: Copy.bundle)
        }
    }

    /// A round trip on a device's screen (#378): "4 ms", or "Under 1 ms" rather than "0 ms".
    static func milliseconds(_ ms: Double) -> String {
        // As text: a number in a lookup would be grouped, "1,200 ms".
        ms < 0.5 ? String(localized: "Under 1 ms", bundle: Copy.bundle) : String(localized: "\(String(Int(ms.rounded()))) ms", bundle: Copy.bundle)
    }

    /// How long ago a device's last handshake was (#378): "Just now" or "2 min ago". Whole minutes,
    /// with no timer: the clock isn't published, so the text moves only when something the screen
    /// watches changes, like the handshake itself every 2 minutes or so while the device sends. A
    /// silent device's row can keep an older age until then. Only shown while it's connected, which
    /// a handshake under 3 minutes old means, so there are no hours.
    static func handshakeAge(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        return minutes < 1 ? String(localized: "Just now", bundle: Copy.bundle) : String(localized: "\(minutes) min ago", bundle: Copy.bundle)
    }
}

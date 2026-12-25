import Foundation

/// The last time sharing stopped by itself or by a Stop (H3), for a note on Home until "Got it".
/// Saved when it stops, since iOS can end Tether soon after, and opening Tether starts sharing again
/// at once, so the stop itself is gone by the time anyone looks. A newer stop takes its place.
/// Foundation only, so `swift test` covers the sentence.
struct LastStop: Codable, Equatable {
    enum Reason: Codable, Equatable {
        /// No device was connected for this long, see `IdleStop`.
        case idle(IdleStop.After)
        /// The battery read this percent, at or under the stop level, not charging, see `LowBatteryStop`.
        case lowBattery(percent: Int)
        /// Stop on a widget, in Control Center or in Shortcuts.
        case byYou
        /// Not charging at When unplugged (#362), see `LowBatteryStop`.
        case unplugged
    }

    let at: Date
    let reason: Reason

    /// What `HotspotSession` stopped for.
    init(_ stopped: IdleStopped) {
        at = stopped.at
        if stopped.byYou {
            reason = .byYou
        } else if stopped.lowBattery == .unplugged {
            reason = .unplugged
        } else if let level = stopped.lowBattery {
            reason = .lowBattery(percent: stopped.batteryPercent ?? level.rawValue)
        } else {
            reason = .idle(stopped.after)
        }
    }

    init(at: Date, reason: Reason) {
        self.at = at
        self.reason = reason
    }

    /// "Sharing stopped today at 2:05 PM. The battery reached 20%."
    func text(now: Date, calendar: Calendar, locale: Locale = .current) -> String {
        let when = Self.when(at, now: now, calendar: calendar, locale: locale)
        return switch reason {
        case let .idle(after): String(localized: "Sharing stopped \(when). No device was connected for \(after.spelledOut).", bundle: Copy.bundle)
        case let .lowBattery(percent): String(localized: "Sharing stopped \(when). The battery reached \(percent)%.", bundle: Copy.bundle)
        case .unplugged: String(localized: "Sharing stopped \(when). The iPhone was unplugged.", bundle: Copy.bundle)
        case .byYou: String(localized: "You stopped sharing \(when), from a widget, Control Center or Shortcuts.", bundle: Copy.bundle)
        }
    }

    /// "today at 2:05 PM", "yesterday at ...", "on October 3 at ...": when, as it goes inside those
    /// sentences.
    static func when(_ date: Date, now: Date, calendar: Calendar, locale: Locale = .current) -> String {
        let time = Format.time(date, calendar: calendar, locale: locale)
        return switch Format.Day(date, now: now, calendar: calendar, locale: locale) {
        case .today: String(localized: "today at \(time)", bundle: Copy.bundle)
        case .yesterday: String(localized: "yesterday at \(time)", bundle: Copy.bundle)
        case let .on(day): String(localized: "on \(day) at \(time)", bundle: Copy.bundle)
        }
    }

    static let key = "home.lastStop"

    static func load(from defaults: UserDefaults) -> LastStop? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(LastStop.self, from: $0) }
    }

    func save(to defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    static func clear(in defaults: UserDefaults) {
        defaults.removeObject(forKey: key)
    }
}

extension IdleStop.After: Codable {}

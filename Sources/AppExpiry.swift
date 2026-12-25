import Foundation

/// When this build stops opening. Signed with a free Apple ID, its provisioning profile lasts
/// 7 days, and nothing warns before the app just fails to launch.
///
/// Tether can only read the profile it was installed with, the `embedded.mobileprovision` in its
/// bundle. Since SideStore 0.6.0 and AltStore 2.2.0, a refresh installs a new profile on the iPhone
/// and leaves the app, that file included, as it was (#424). iOS then goes by the newer profile, and
/// Tether can't see it. So the date Tether knows is when it stops opening unless it was refreshed
/// since this copy was signed, and everything that says it names that day. The day is the profile's
/// CreationDate: SideStore and AltStore sign Tether as they install it, but a build can also be
/// installed days after it was signed, so it isn't called the install day.
enum AppExpiry {
    /// How long before the date the main screen starts saying so.
    static let warnBefore: TimeInterval = 3 * 86_400

    /// The bundle's profile: when it ends and when it was made, which is when this copy was signed
    /// for the install.
    struct Profile: Equatable {
        var expires: Date
        var created: Date?
    }

    /// The installed profile. Nil on the simulator and in a test run, which have no profile.
    static var installed: Profile? {
        Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap(profile(from:))
    }

    /// What Tether still knows at a launch. Launched after the bundle's profile ended, iOS let it
    /// open with a later one, from a refresh, so that date says nothing any more and there's no
    /// date to show.
    static func known(_ profile: Profile?, launched: Date) -> Profile? {
        profile.flatMap { $0.expires > launched ? $0 : nil }
    }

    /// The profile is a signed blob with its plist in clear text inside.
    static func profile(from data: Data) -> Profile? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil),
              let dict = plist as? [String: Any],
              let expires = dict["ExpirationDate"] as? Date
        else { return nil }
        return Profile(expires: expires, created: dict["CreationDate"] as? Date)
    }

    /// The expiry alone, see `profile(from:)`.
    static func date(fromProfile data: Data) -> Date? { profile(from: data)?.expires }

    /// What to tell the user, nil while more than `warnBefore` is left. Counted in calendar days,
    /// so 9 am the day after tomorrow is "in 2 days" at any hour today.
    static func warning(expires: Date, created: Date?, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String? {
        when(expires: expires, now: now, calendar: calendar).map {
            String(localized: "Tether stops opening \($0) \(unless(created, calendar: calendar, locale: locale)). \(refresh)", bundle: Copy.bundle,
                   comment: "When, like “tomorrow”; unless what, “if it hasn't been refreshed since Dec 7”; then what to do.")
        }
    }

    /// The notification's title and body, also once a day within `warnBefore`.
    static func notice(when: String, created: Date?, calendar: Calendar = .current, locale: Locale = .current) -> (title: String, body: String) {
        (String(localized: "Tether may stop opening \(when)", bundle: Copy.bundle), String(localized: "It will \(unless(created, calendar: calendar, locale: locale)). \(refresh)", bundle: Copy.bundle))
    }

    /// "if it hasn't been refreshed since Dec 7": a refresh since then moved the date, out of Tether's sight.
    static func unless(_ created: Date?, calendar: Calendar = .current, locale: Locale = .current) -> String {
        guard created != nil else { return String(localized: "if it hasn't been refreshed since this copy was signed", bundle: Copy.bundle) }
        return String(localized: "if it hasn't been refreshed since \(signedDay(created, calendar: calendar, locale: locale))", bundle: Copy.bundle)
    }

    /// "Dec 7" in the US, "7 Dec" in the UK, or "this copy was signed" for a profile without the day.
    static func signedDay(_ created: Date?, calendar: Calendar = .current, locale: Locale = .current) -> String {
        created.map { $0.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).month(.abbreviated).day()) }
            ?? String(localized: "this copy was signed", bundle: Copy.bundle)
    }

    /// What to do before it stops opening, the same on Home, in the notification and in Settings (L8).
    static var refresh: String { String(localized: "Refresh it in SideStore or AltStore, or reinstall it, before then.", bundle: Copy.bundle) }

    /// Settings > About, under when it stops opening.
    static func about(created: Date?, calendar: Calendar = .current, locale: Locale = .current) -> String {
        guard let created else {
            return String(localized: "With a free Apple ID, Tether stops opening after 7 days. \(refresh) That date counts from when this copy of Tether was signed. A refresh in SideStore or AltStore since then moves it later, and Tether can't see the new date.", bundle: Copy.bundle)
        }
        return String(localized: "With a free Apple ID, Tether stops opening after 7 days. \(refresh) That date counts from \(signedDay(created, calendar: calendar, locale: locale)), when this copy of Tether was signed. A refresh in SideStore or AltStore since then moves it later, and Tether can't see the new date.", bundle: Copy.bundle)
    }

    /// "today", "tomorrow" or "in 2 days", for the warning and the notification. Nil while more
    /// than `warnBefore` is left.
    static func when(expires: Date, now: Date, calendar: Calendar = .current) -> String? {
        guard expires.timeIntervalSince(now) <= warnBefore else { return nil }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: expires)).day ?? 0
        return days <= 0 ? String(localized: "today", bundle: Copy.bundle) : days == 1 ? String(localized: "tomorrow", bundle: Copy.bundle) : String(localized: "in \(days) days", bundle: Copy.bundle)
    }
}

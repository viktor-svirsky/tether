import Foundation

/// A device's link to this iPhone as the server last measured it (#378), see probeResult in
/// WireGuard/probe.go: `count` pings over the hotspot, through its tunnel, when its screen shows
/// and again on Measure again. Foundation only, with what its screen says, so `swift test` covers it.
struct LinkQuality: Equatable {
    /// A series runs now. The numbers are the last one's, if there was one.
    var measuring = false
    var sent = 0
    var got = 0
    /// Milliseconds: the middle reply, and the mean jump from one reply to the next. 0 with no reply.
    var ping = 0.0
    var jitter = 0.0
    /// Milliseconds, only when no ping came back: the round trip gVisor measures on the device's TCP
    /// connections, and how much it varies. 0 with no connection that measured one.
    var tcpPing = 0.0
    var tcpJitter = 0.0
    /// When the last series ended. Nil before one did.
    var at: Date?

    /// Pings in a series, and the time between them: about 5 seconds with the last one's wait.
    static let count = 20
    static let everyMs = 200

    /// A row under "Link to this iPhone", without the last handshake, which the peer stats have.
    struct Row: Equatable {
        /// For the UI tests: "ping", "jitter" or "lost".
        let id: String
        let label: String
        let value: String
    }

    var rows: [Row] {
        if at == nil { return [Row(id: "ping", label: String(localized: "Ping", bundle: Copy.bundle), value: measuring ? String(localized: "Measuring", bundle: Copy.bundle) : String(localized: "Not measured yet", bundle: Copy.bundle))] }
        if got > 0 {
            return [Row(id: "ping", label: String(localized: "Ping", bundle: Copy.bundle), value: Format.milliseconds(ping)),
                    Row(id: "jitter", label: String(localized: "Jitter", bundle: Copy.bundle), value: Format.milliseconds(jitter)),
                    Row(id: "lost", label: String(localized: "Lost", bundle: Copy.bundle), value: String(localized: "\(sent - got) of \(sent)", bundle: Copy.bundle))]
        }
        if tcpPing > 0 {
            return [Row(id: "ping", label: String(localized: "Ping", bundle: Copy.bundle), value: Format.milliseconds(tcpPing)),
                    Row(id: "jitter", label: String(localized: "Jitter", bundle: Copy.bundle), value: Format.milliseconds(tcpJitter)),
                    Row(id: "lost", label: String(localized: "Lost", bundle: Copy.bundle), value: String(localized: "Not measured", bundle: Copy.bundle))]
        }
        return [Row(id: "ping", label: String(localized: "Ping", bundle: Copy.bundle), value: String(localized: "No reply", bundle: Copy.bundle))]
    }

    /// Under the rows: how and when it was measured, and what a missing reply means. Nil before any
    /// series. `name` is the device's.
    func footer(name: String, calendar: Calendar = .current, locale: Locale = .current, wiFi: Bool = false) -> String? {
        if measuring {
            return wiFi ? String(localized: "Measuring with \(Self.count) pings over Wi-Fi.", bundle: Copy.bundle)
                        : String(localized: "Measuring with \(Self.count) pings over the hotspot.", bundle: Copy.bundle)
        }
        guard let at else { return nil }
        let time = at.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
        if got > 0 {
            return wiFi ? String(localized: "\(sent) pings over Wi-Fi at \(time).", bundle: Copy.bundle)
                        : String(localized: "\(sent) pings over the hotspot at \(time).", bundle: Copy.bundle)
        }
        if tcpPing > 0 { return String(localized: "\(name) didn't answer \(sent) pings, so these are from its connections at \(time). Loss isn't measured then.", bundle: Copy.bundle) }
        return String(localized: "\(name) didn't answer \(sent) pings at \(time). Some devices don't answer pings, so this alone doesn't mean the link is down.", bundle: Copy.bundle)
    }
}

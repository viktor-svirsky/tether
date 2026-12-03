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
        if at == nil { return [Row(id: "ping", label: "Ping", value: measuring ? "Measuring" : "Not measured yet")] }
        if got > 0 {
            return [Row(id: "ping", label: "Ping", value: Format.milliseconds(ping)),
                    Row(id: "jitter", label: "Jitter", value: Format.milliseconds(jitter)),
                    Row(id: "lost", label: "Lost", value: "\(sent - got) of \(sent)")]
        }
        if tcpPing > 0 {
            return [Row(id: "ping", label: "Ping", value: Format.milliseconds(tcpPing)),
                    Row(id: "jitter", label: "Jitter", value: Format.milliseconds(tcpJitter)),
                    Row(id: "lost", label: "Lost", value: "Not measured")]
        }
        return [Row(id: "ping", label: "Ping", value: "No reply")]
    }

    /// Under the rows: how and when it was measured, and what a missing reply means. Nil before any
    /// series. `name` is the device's.
    func footer(name: String, calendar: Calendar = .current, locale: Locale = .current) -> String? {
        if measuring { return "Measuring with \(Self.count) pings over the hotspot." }
        guard let at else { return nil }
        let time = at.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
        if got > 0 { return "\(sent) pings over the hotspot at \(time)." }
        if tcpPing > 0 { return "\(name) didn't answer \(sent) pings, so these are from its connections at \(time). Loss isn't measured then." }
        return "\(name) didn't answer \(sent) pings at \(time). Some devices don't answer pings, so this alone doesn't mean the link is down."
    }
}

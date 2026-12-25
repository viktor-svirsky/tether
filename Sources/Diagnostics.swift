import Foundation

/// The Diagnostics screen in Settings (#256): the server's counters, in the order a device's traffic
/// meets them, so the first one that stays at 0 says where it stops. A tap on a row copies its value,
/// and Copy all copies every row for a bug report (L5). Foundation only, so `swift test` covers it. `DiagnosticsView` draws it.
enum Diagnostics {
    struct Row: Equatable, Identifiable {
        /// Its accessibility identifier is "diagnostics.<id>".
        let id: String
        let title: String
        /// What the row shows, and what a tap copies.
        let value: String
        /// A text that can be long goes under its title, not beside it.
        var wide = false
    }

    struct Section: Equatable, Identifiable {
        let id: String
        let title: String
        /// "" for none.
        let footer: String
        let rows: [Row]
    }

    /// Not `sharing`, there's nothing to count: the first footer says so, and the others, which
    /// explain a 0, are left out. The rows stay, so the screen shows what it will count.
    static func sections(_ d: ServerDiagnostics, sharing: Bool) -> [Section] {
        let port = sharing ? String(localized: "UDP in stays at 0 when nothing from a device reaches this iPhone. Rejected messages often mean a config that no longer works. The counts start again each time sharing starts. Tap a row to copy its value, or Copy all for a bug report.", bundle: Copy.bundle)
            : String(localized: "Tether isn't sharing, so there's nothing to count. Start sharing, then come back.", bundle: Copy.bundle)
        let tunnel = sharing ? String(localized: "Packets in stays at 0 when a device's tunnel sends nothing to Tether. Dropped packets come from an address the device's config doesn't give it, like a router's clients before Tether finds the router.", bundle: Copy.bundle) : ""
        let out = sharing ? String(localized: "The connections this iPhone makes for your devices.", bundle: Copy.bundle) : ""
        return [
            Section(id: "port", title: String(localized: "WireGuard port", bundle: Copy.bundle), footer: port, rows: [
                Row(id: "listening", title: String(localized: "Listening on", bundle: Copy.bundle), value: d.listening.isEmpty ? String(localized: "Not listening", bundle: Copy.bundle) : d.listening.joined(separator: ", "), wide: true),
                Row(id: "udpIn", title: String(localized: "UDP in", bundle: Copy.bundle), value: count(d.udpIn)),
                Row(id: "udpFrom", title: String(localized: "Last UDP from", bundle: Copy.bundle), value: text(d.udpFrom, none: String(localized: "None yet", bundle: Copy.bundle)), wide: true),
                Row(id: "rejected", title: String(localized: "Rejected messages", bundle: Copy.bundle), value: count(d.rejected)),
                Row(id: "replyFailed", title: String(localized: "Replies not sent", bundle: Copy.bundle), value: count(d.replyFailed)),
                Row(id: "replyError", title: String(localized: "Last send error", bundle: Copy.bundle), value: text(d.replyError, none: String(localized: "None", bundle: Copy.bundle)), wide: true),
            ]),
            Section(id: "tunnel", title: String(localized: "Tunnel", bundle: Copy.bundle), footer: tunnel, rows: [
                Row(id: "packetsIn", title: String(localized: "Packets in", bundle: Copy.bundle), value: count(d.packetsIn)),
                Row(id: "disallowed", title: String(localized: "Dropped for their source address", bundle: Copy.bundle), value: count(d.disallowed)),
            ]),
            Section(id: "out", title: String(localized: "Out to the internet", bundle: Copy.bundle), footer: out, rows: [
                Row(id: "tcpTried", title: String(localized: "TCP connections tried", bundle: Copy.bundle), value: count(d.tcpTried)),
                Row(id: "tcpFailed", title: String(localized: "TCP connections failed", bundle: Copy.bundle), value: count(d.tcpFailed)),
                Row(id: "udpFailed", title: String(localized: "UDP sends failed", bundle: Copy.bundle), value: count(d.udpFailed)),
                Row(id: "nat64", title: String(localized: "NAT64 prefix", bundle: Copy.bundle), value: text(d.nat64, none: String(localized: "Not needed yet", bundle: Copy.bundle)), wide: true),
                Row(id: "lastError", title: String(localized: "Last connection error", bundle: Copy.bundle), value: text(d.lastError, none: String(localized: "None", bundle: Copy.bundle)), wide: true),
            ]),
        ]
    }

    /// `sections` in English, which is what gets copied for a bug report.
    static func english(_ d: ServerDiagnostics, sharing: Bool) -> [Section] {
        Copy.inEnglish { sections(d, sharing: sharing) }
    }

    /// What Copy all copies: `header`, the log's first line (Tether's version, iOS and the iPhone), then
    /// each section's title and its rows as "Title: value". Footers are left out: they explain the
    /// screen, not this iPhone.
    static func all(_ sections: [Section], header: String) -> String {
        ([header] + sections.map { section in
            ([section.title] + section.rows.map { "\($0.title): \($0.value)" }).joined(separator: "\n")
        }).joined(separator: "\n\n")
    }

    /// What a copy puts on the pasteboard, Copy all or one row (#425): each line through
    /// `LogRedaction`, like the shared log, since the screen suggests it for a bug report. The last
    /// connection error names where another device's traffic went, and on an IPv6-only carrier the
    /// listening addresses hold the iPhone's own.
    static func forCopy(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { LogRedaction.redact(String($0)) }.joined(separator: "\n")
    }

    /// How long a copy stays on the pasteboard. It's also kept off Universal Clipboard.
    static let copyLasts: TimeInterval = 10 * 60

    private static func count(_ n: UInt64) -> String { n.formatted() }

    private static func text(_ s: String, none: String) -> String { s.isEmpty ? none : s }
}

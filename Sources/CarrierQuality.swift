import Foundation

/// This iPhone's link to the internet over its carrier as the server last measured it (#378), see
/// carrierResult in WireGuard/carrier.go: `count` pings from the iPhone to the DNS server the devices'
/// lookups go to, so Tether talks to nothing new, when Tether comes on screen while sharing and again
/// on Measure again, with what the session knew as the series started. Foundation only, with what the
/// main screen says of it, so `swift test` covers it. Signal strength has no public API.
struct CarrierQuality: Equatable {
    /// A series runs now. The numbers are the last one's, if there was one.
    var measuring = false
    /// The address pinged. Nil before a series.
    var target: String?
    var sent = 0
    var got = 0
    /// Milliseconds: the middle reply, and the mean jump from one reply to the next. 0 with no reply.
    var ping = 0.0
    var jitter = 0.0
    /// The iPhone had no route for the first ping, so none went out: on an IPv6-only carrier without
    /// a CLAT, where the pings are IPv4 only for now, with no connection at all, or with none to that
    /// one address, which a VPN or a network can leave out.
    var noRoute = false
    /// When the last series ended. Nil before one did.
    var at: Date?
    /// The data line's radio as the screen says it, like "5G", read as the series started. Nil when
    /// iOS doesn't say.
    var network: String?
    /// The carrier gives this iPhone IPv6 only, which tells no IPv4 route from no connection.
    var ipv6Only = false
    /// The route to `target` went through a VPN, so the pings did.
    var throughVPN = false
    /// The DNS server picked has no address to ping, see `target(for:)`: nothing was measured.
    var noAddress = false
    /// The server's number for the series behind the numbers, 0 before one ended, and for the one
    /// running, 0 with none. Counted from 1 in each run of the server, see carrier.go.
    var series = 0
    var running = 0
    /// The address the running series pings, which can be another than `target`, the last one's.
    var measuringTarget: String?

    /// Pings in a series, and the time between them: about 12 seconds with the last one's wait.
    /// Slower than a device's link, so a carrier that limits pings holds back fewer.
    static let count = 20
    static let everyMs = 500

    /// The DNS server's first address, 1.1.1.1 by default. Nil for Control D, asked over HTTPS by name.
    /// Every server the devices can pick otherwise is IPv4, see `DNSChoice.servers(typed:)`.
    static func target(for upstream: DNSChoice.Upstream) -> String? {
        if case let .servers(servers) = upstream { return servers.first }
        return nil
    }

    var rows: [LinkQuality.Row] {
        let network = network.map { [LinkQuality.Row(id: "network", label: "Network", value: $0)] } ?? []
        if noAddress { return network + [.init(id: "ping", label: "Ping", value: "Can't measure")] }
        guard at != nil else { return network + [.init(id: "ping", label: "Ping", value: measuring ? "Measuring" : "Not measured yet")] }
        if noRoute { return network + [.init(id: "ping", label: "Ping", value: ipv6Only ? "Can't measure yet" : "Can't reach")] }
        if got > 0 {
            return network + [.init(id: "ping", label: "Ping", value: Format.milliseconds(ping)),
                              .init(id: "jitter", label: "Jitter", value: Format.milliseconds(jitter)),
                              .init(id: "lost", label: "Lost", value: "\(sent - got) of \(sent)")]
        }
        return network + [.init(id: "ping", label: "Ping", value: "No reply")]
    }

    /// Under the rows: how and when it was measured, and what a lost ping or no reply means. Nil
    /// before any series.
    func footer(calendar: Calendar = .current, locale: Locale = .current) -> String? {
        if noAddress { return "Tether measures with pings to your DNS server, and Control D is asked over HTTPS, with no address to ping." }
        let server = target.map { "your DNS server (\($0))" } ?? "your DNS server"
        let vpn = throughVPN ? " With a VPN on, the pings go through it, and some VPN apps answer them on the iPhone itself: turn the VPN off, and Only share through a VPN with it, to measure the carrier." : ""
        let time = at?.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute())
        if measuring {
            let measuring = "Measuring with \(Self.count) pings to \(measuringTarget.map { "your DNS server (\($0))" } ?? "your DNS server")."
            // The numbers shown are the last series', with its own VPN, not the running one's.
            guard let time else { return measuring + vpn }
            return measuring + " Until then, what's above is from \(time)" + (throughVPN && !noRoute ? ", through a VPN, which may have answered the pings itself." : ".")
        }
        guard let time else { return nil }
        if noRoute {
            return ipv6Only ? "Your carrier gives this iPhone IPv6 only, and Tether measures with IPv4 pings for now."
                            : "This iPhone had no way to reach \(server) at \(time), so no ping went out: no internet connection, or none to that server."
        }
        if got == 0 {
            return "Your DNS server\(target.map { " (\($0))" } ?? "") didn't answer \(sent) pings at \(time). Some servers and carriers block pings, so this alone doesn't mean the internet is down." + vpn
        }
        let measured = "\(sent) pings from this iPhone to \(server) at \(time)."
        return (got == sent ? measured : "\(measured) Carriers may slow down or drop pings, so some lost here doesn't always mean lost data.") + vpn
    }

    /// "5G" from "CTRadioAccessTechnologyNR" (or NRNSA, as the status bar says both), "LTE", "3G" or
    /// "2G". Nil for none, or one this version doesn't know.
    static func network(radio: String?) -> String? {
        let prefix = "CTRadioAccessTechnology"
        guard let radio, radio.hasPrefix(prefix) else { return nil }
        switch radio.dropFirst(prefix.count) {
        case "NR", "NRNSA": return "5G"
        case "LTE": return "LTE"
        case "WCDMA", "HSDPA", "HSUPA", "CDMAEVDORev0", "CDMAEVDORevA", "CDMAEVDORevB", "eHRPD": return "3G"
        case "GPRS", "Edge", "CDMA1x": return "2G"
        default: return nil
        }
    }
}

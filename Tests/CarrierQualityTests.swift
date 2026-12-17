import XCTest
@testable import TetherCore

/// What the main screen says about the carrier (#378), see `CarrierQuality`.
final class CarrierQualityTests: XCTestCase {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()
    private let us = Locale(identifier: "en_US")
    /// 6:01 PM in New York.
    private var at: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 17, hour: 18, minute: 1))! }

    private func rows(_ carrier: CarrierQuality) -> [String] { carrier.rows.map { "\($0.label): \($0.value)" } }
    private func footer(_ carrier: CarrierQuality) -> String? {
        carrier.footer(calendar: calendar, locale: us)?
            .replacingOccurrences(of: "\u{202F}", with: " ") // the narrow space some versions put before PM
    }

    /// Every ping back: the network, then ping, jitter and loss, in a device's link's words, to the
    /// DNS server it pinged.
    func testAnsweredPingsShowTheNetworkPingJitterAndLoss() {
        let carrier = CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 38.4, jitter: 6.2, at: at, network: "5G")
        XCTAssertEqual(rows(carrier), ["Network: 5G", "Ping: 38 ms", "Jitter: 6 ms", "Lost: 0 of 20"])
        XCTAssertEqual(footer(carrier), "20 pings from this iPhone to your DNS server (1.1.1.1) at 6:01 PM.")
    }

    /// Some lost: carriers may hold pings back, so it says this isn't always lost data.
    func testSomeLostSaysCarriersMayHoldPingsBack() {
        let carrier = CarrierQuality(target: "9.9.9.9", sent: 20, got: 17, ping: 52, jitter: 14, at: at, network: "LTE")
        XCTAssertEqual(rows(carrier), ["Network: LTE", "Ping: 52 ms", "Jitter: 14 ms", "Lost: 3 of 20"])
        XCTAssertEqual(footer(carrier), "20 pings from this iPhone to your DNS server (9.9.9.9) at 6:01 PM. Carriers may slow down or drop pings, so some lost here doesn't always mean lost data.")
    }

    /// With a VPN carrying the internet, the pings go through it, and some VPN apps answer them on the
    /// iPhone itself (Shadowrocket showed 1 ms, #459): the footer says to turn it off to measure the carrier.
    func testThroughAVPNTheFooterSaysSo() {
        let vpn = " With a VPN on, the pings go through it, and some VPN apps answer them on the iPhone itself: turn the VPN off, and Only share through a VPN with it, to measure the carrier."
        let measured = CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 38, jitter: 6, at: at, throughVPN: true)
        XCTAssertEqual(footer(measured), "20 pings from this iPhone to your DNS server (1.1.1.1) at 6:01 PM." + vpn)
        let noReply = CarrierQuality(target: "1.1.1.1", sent: 20, got: 0, at: at, throughVPN: true)
        XCTAssertEqual(footer(noReply)?.hasSuffix(vpn), true)
        XCTAssertEqual(footer(CarrierQuality(measuring: true, throughVPN: true, running: 1, measuringTarget: "1.1.1.1")),
                       "Measuring with 20 pings to your DNS server (1.1.1.1)." + vpn, "the first series, with no numbers yet")
    }

    /// The first series: nothing to show yet but that it measures, and the network.
    func testTheFirstSeriesSaysMeasuring() {
        let carrier = CarrierQuality(measuring: true, network: "5G", running: 1, measuringTarget: "1.1.1.1")
        XCTAssertEqual(rows(carrier), ["Network: 5G", "Ping: Measuring"])
        XCTAssertEqual(footer(carrier), "Measuring with 20 pings to your DNS server (1.1.1.1).")
    }

    /// A later series keeps the last numbers while it runs, with what their own series had: its
    /// network, and its VPN, said as the last numbers', never the running series'. The footer names
    /// the server the running one pings, which can be another one.
    func testALaterSeriesKeepsTheLastNumbers() {
        var carrier = CarrierQuality(measuring: true, target: "1.1.1.1", sent: 20, got: 20, ping: 40, jitter: 5, at: at,
                                     series: 1, running: 2, measuringTarget: "9.9.9.9")
        XCTAssertEqual(rows(carrier), ["Ping: 40 ms", "Jitter: 5 ms", "Lost: 0 of 20"], "no network row when iOS doesn't say")
        XCTAssertEqual(footer(carrier), "Measuring with 20 pings to your DNS server (9.9.9.9). Until then, what's above is from 6:01 PM.")
        carrier.network = "LTE"
        carrier.throughVPN = true
        XCTAssertEqual(rows(carrier).first, "Network: LTE")
        XCTAssertEqual(footer(carrier), "Measuring with 20 pings to your DNS server (9.9.9.9). Until then, what's above is from 6:01 PM, through a VPN, which may have answered the pings itself.")
        let noRoute = CarrierQuality(measuring: true, target: "1.1.1.1", noRoute: true, at: at, throughVPN: true,
                                     series: 1, running: 2, measuringTarget: "1.1.1.1")
        XCTAssertEqual(footer(noRoute), "Measuring with 20 pings to your DNS server (1.1.1.1). Until then, what's above is from 6:01 PM.",
                       "no ping went out, through a VPN or not")
    }

    /// No reply at all: No reply, and that some servers and carriers block pings.
    func testNoReplySaysSomeBlockPings() {
        let carrier = CarrierQuality(target: "1.1.1.1", sent: 20, got: 0, at: at, network: "5G")
        XCTAssertEqual(rows(carrier), ["Network: 5G", "Ping: No reply"])
        XCTAssertEqual(footer(carrier), "Your DNS server (1.1.1.1) didn't answer 20 pings at 6:01 PM. Some servers and carriers block pings, so this alone doesn't mean the internet is down.")
    }

    /// No route on an IPv6-only carrier: no IPv4 for apps, so it can't be measured yet. It says why,
    /// and nothing about whether the devices get through, which no IPv4 ping can tell.
    func testNoRouteOnAnIPv6OnlyCarrierSaysItCantBeMeasuredYet() {
        let carrier = CarrierQuality(target: "1.1.1.1", noRoute: true, at: at, network: "5G", ipv6Only: true, throughVPN: true)
        XCTAssertEqual(rows(carrier), ["Network: 5G", "Ping: Can't measure yet"])
        XCTAssertEqual(footer(carrier), "Your carrier gives this iPhone IPv6 only, and Tether measures with IPv4 pings for now.")
    }

    /// No route anywhere else: no cellular data at all, in a dead zone or during a call on a carrier
    /// with no data then, or none to that one server, which a VPN or a network can leave out. It
    /// says what it knows, the way to that server, not that the internet is down. Not IPv6 only, and
    /// not a reason the devices still get through.
    func testNoRouteElsewhereSaysTheServerCouldntBeReached() {
        let carrier = CarrierQuality(target: "1.1.1.1", noRoute: true, at: at, network: "LTE")
        XCTAssertEqual(rows(carrier), ["Network: LTE", "Ping: Can't reach"])
        XCTAssertEqual(footer(carrier), "This iPhone had no way to reach your DNS server (1.1.1.1) at 6:01 PM, so no ping went out: no internet connection, or none to that server.")
        let throughVPN = CarrierQuality(target: "1.1.1.1", noRoute: true, at: at, network: "LTE", throughVPN: true)
        XCTAssertEqual(footer(throughVPN), footer(carrier), "no ping went out, so nothing about a VPN answering them")
    }

    /// A DNS server with no IPv4 address, Control D's profile, has nothing to ping: the card says why,
    /// whatever the server measured before.
    func testADNSServerWithNoAddressCantBeMeasured() {
        let carrier = CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 38, jitter: 6, at: at, network: "5G", noAddress: true)
        XCTAssertEqual(rows(carrier), ["Network: 5G", "Ping: Can't measure"])
        XCTAssertEqual(footer(carrier), "Tether measures with pings to your DNS server, and Control D is asked over HTTPS, with no address to ping.")
    }

    /// Before any series, and with none running.
    func testNothingMeasuredYet() {
        XCTAssertEqual(rows(CarrierQuality()), ["Ping: Not measured yet"])
        XCTAssertNil(footer(CarrierQuality()))
    }

    /// The address pinged is the DNS server's, the first of two, so Tether talks to nothing new.
    /// Control D's profile, asked over HTTPS, has none.
    func testTheTargetIsTheDNSServersFirstAddress() {
        XCTAssertEqual(CarrierQuality.target(for: DNSChoice.defaultUpstream), "1.1.1.1")
        XCTAssertEqual(CarrierQuality.target(for: .servers(["9.9.9.9", "149.112.112.112"])), "9.9.9.9")
        XCTAssertEqual(CarrierQuality.target(for: .servers(["203.0.113.5"])), "203.0.113.5")
        XCTAssertNil(CarrierQuality.target(for: .servers([])))
        XCTAssertNil(CarrierQuality.target(for: .doh(URL(string: "https://dns.controld.com/abc123")!)))
    }

    /// The data line's radio as people know it. Signal strength has no public API, so there's none.
    func testTheNetworkIsTheRadiosGeneration() {
        let cases: [(radio: String?, network: String?)] = [
            ("CTRadioAccessTechnologyNR", "5G"), ("CTRadioAccessTechnologyNRNSA", "5G"),
            ("CTRadioAccessTechnologyLTE", "LTE"),
            ("CTRadioAccessTechnologyWCDMA", "3G"), ("CTRadioAccessTechnologyHSDPA", "3G"), ("CTRadioAccessTechnologyHSUPA", "3G"),
            ("CTRadioAccessTechnologyCDMAEVDORev0", "3G"), ("CTRadioAccessTechnologyCDMAEVDORevA", "3G"),
            ("CTRadioAccessTechnologyCDMAEVDORevB", "3G"), ("CTRadioAccessTechnologyeHRPD", "3G"),
            ("CTRadioAccessTechnologyGPRS", "2G"), ("CTRadioAccessTechnologyEdge", "2G"), ("CTRadioAccessTechnologyCDMA1x", "2G"),
            ("CTRadioAccessTechnologySomethingNew", nil), ("", nil), (nil, nil),
        ]
        for c in cases {
            XCTAssertEqual(CarrierQuality.network(radio: c.radio), c.network, "\(c.radio ?? "nil")")
        }
    }
}

import Darwin
@testable import TetherCore
import XCTest

/// How a failed socket or connect reads in the VPN check (#332): only an answer that says there's no
/// route is "none". Anything else is "unknown", which counts against a VPN, so a failure can't let
/// devices through.
final class InterfacesTests: XCTestCase {
    func testASocketForAFamilyTheIPhoneLacksIsNoRoute() {
        XCTAssertEqual(Interfaces.Route(socketFailed: EAFNOSUPPORT), Interfaces.Route.none)
        XCTAssertEqual(Interfaces.Route(socketFailed: EPROTONOSUPPORT), Interfaces.Route.none)
    }

    func testAnyOtherSocketFailureIsUnknown() {
        XCTAssertEqual(Interfaces.Route(socketFailed: EMFILE), .unknown, "no socket left says nothing about routes")
        XCTAssertEqual(Interfaces.Route(socketFailed: ENOBUFS), .unknown)
    }

    func testAConnectWithNoRouteIsNoRoute() {
        for code in [ENETUNREACH, EHOSTUNREACH, ENETDOWN, EADDRNOTAVAIL] {
            XCTAssertEqual(Interfaces.Route(connectFailed: code), Interfaces.Route.none, "errno \(code)")
        }
    }

    func testAnyOtherConnectFailureIsUnknown() {
        for code in [EACCES, EPERM, EINVAL, ENOBUFS] {
            XCTAssertEqual(Interfaces.Route(connectFailed: code), .unknown, "errno \(code)")
        }
    }

    /// An unknown route keeps the VPN check from finding one, whatever the other routes say.
    func testAnUnknownRouteMeansNoVPN() {
        let interfaces = ["utun5: 10.0.0.2"]
        XCTAssertEqual(Interfaces.vpn(in: interfaces, routes: [.local("10.0.0.2")]), "utun5")
        XCTAssertNil(Interfaces.vpn(in: interfaces, routes: [.local("10.0.0.2"), .unknown]))
    }

    /// A tunnel for IPv4 while IPv6 leaves over cellular, or the other way round: no VPN, but the
    /// reading says which family the tunnel carries (#334).
    func testATunnelForOneFamilyIsNoVPNButSaysWhich() {
        let lines = ["pdp_ip0: 10.180.2.3", "pdp_ip0: 2607:fb90:1234::5", "utun5: 10.2.0.2", "utun5: fd00::2"]
        let v4 = Interfaces.Route.local("10.2.0.2"), v6 = Interfaces.Route.local("fd00::2")
        let cell4 = Interfaces.Route.local("10.180.2.3"), cell6 = Interfaces.Route.local("2607:fb90:1234::5")
        XCTAssertEqual(Interfaces.onlyFamily(in: lines, routes: [v4, v4, cell6, cell6]), .ipv4)
        XCTAssertEqual(Interfaces.onlyFamily(in: lines, routes: [cell4, cell4, v6, v6]), .ipv6)
        XCTAssertNil(Interfaces.onlyFamily(in: lines, routes: [v4, cell4, cell6, cell6]), "IPv4 half in the tunnel")
        XCTAssertNil(Interfaces.onlyFamily(in: lines, routes: [cell4, cell4, cell6, cell6]), "no tunnel at all")
        XCTAssertNil(Interfaces.onlyFamily(in: lines, routes: [v4, v4, .none, .none]), "no IPv6 route: that is a VPN")
        XCTAssertNil(Interfaces.onlyFamily(in: lines, routes: [v4, v4, cell6, .unknown]), "a route nothing is known about")
        XCTAssertNil(Interfaces.onlyFamily(in: lines, routes: [v4, v4, .local("2001:db8::9"), cell6]), "an address on no interface")
    }

    /// The reading: a VPN for both families is one, with nothing more to say. One for IPv4 only isn't.
    func testTheReadingSaysWhyThereIsNoVPN() {
        let lines = ["pdp_ip0: 10.180.2.3", "pdp_ip0: 2607:fb90:1234::5", "utun5: 10.2.0.2", "utun5: fd00::2"]
        let both = { (host: String) -> Interfaces.Route in .local(host.contains(":") ? "fd00::2" : "10.2.0.2") }
        let v4Only = { (host: String) -> Interfaces.Route in .local(host.contains(":") ? "2607:fb90:1234::5" : "10.2.0.2") }
        XCTAssertEqual(Interfaces.reading(nat64: { nil }, addresses: lines, route: both), Interfaces.Reading(vpn: "utun5"))
        XCTAssertEqual(Interfaces.reading(nat64: { nil }, addresses: lines, route: v4Only), Interfaces.Reading(onlyFamily: .ipv4))
        XCTAssertNil(Interfaces.internetVPN(nat64: { nil }, addresses: lines, route: v4Only), "still no VPN: blocking stays as it was")
    }

    /// No route for a family the iPhone has, on cellular or Wi-Fi, is a route that failed for a
    /// moment, not an answer (#330): it counts against a VPN, so the devices aren't let through while
    /// that family goes around the tunnel. No route for a family it doesn't have is still an answer.
    func testNoRouteForAFamilyTheIPhoneHasIsNotAVPN() {
        let dualStack = ["pdp_ip0: 10.180.2.3", "pdp_ip0: 2607:fb90:1234::5", "pdp_ip0: fe80::1%pdp_ip0", "utun5: 10.2.0.2"]
        let v6Fails = { (host: String) -> Interfaces.Route in host.contains(":") ? .none : .local("10.2.0.2") }
        XCTAssertNil(Interfaces.internetVPN(nat64: { nil }, addresses: dualStack, route: v6Fails), "IPv6 failed for a moment")

        let ipv4Only = ["pdp_ip0: 10.180.2.3", "pdp_ip0: fe80::1%pdp_ip0", "utun5: 10.2.0.2"]
        XCTAssertEqual(Interfaces.internetVPN(nat64: { nil }, addresses: ipv4Only, route: v6Fails), "utun5",
                       "only a link-local IPv6 address: the iPhone has no IPv6 to leave by")

        let ipv6OnlyWithCLAT = ["pdp_ip0: 2607:fb90:1234::5", "pdp_ip0: 192.0.0.4", "utun5: fd00::2"]
        let v4Fails = { (host: String) -> Interfaces.Route in host.contains(":") ? .local("fd00::2") : .none }
        XCTAssertEqual(Interfaces.internetVPN(nat64: { nil }, addresses: ipv6OnlyWithCLAT, route: v4Fails), "utun5",
                       "the CLAT address isn't IPv4 of the carrier's own")

        let wifi = ["en0: 192.168.1.184", "pdp_ip0: 2607:fb90:1234::5", "utun5: fd00::2"]
        XCTAssertNil(Interfaces.internetVPN(nat64: { nil }, addresses: wifi, route: v4Fails), "IPv4 on Wi-Fi failed for a moment")

        let tunnelOnly = ["pdp_ip0: 2607:fb90:1234::5", "utun5: 10.2.0.2", "utun5: fd00::2", "bridge100: 172.20.10.1"]
        XCTAssertEqual(Interfaces.internetVPN(nat64: { nil }, addresses: tunnelOnly, route: v4Fails), "utun5",
                       "IPv4 only on the tunnel and the hotspot: the carrier gives none")

        // IPv4 on another pdp_ip counts too, and fails closed: on dual SIM the data line isn't always
        // pdp_ip0. On an IPv6-only carrier whose VoLTE has IPv4 on pdp_ip1 that keeps the devices out
        // while a route can't be read, a pause that's wrong, never a family around the tunnel.
        let dataOnPdpIP1 = ["pdp_ip0: 2607:fb90:1234::5", "pdp_ip1: 10.170.0.9", "utun5: fd00::2"]
        XCTAssertNil(Interfaces.internetVPN(nat64: { nil }, addresses: dataOnPdpIP1, route: v4Fails),
                     "IPv4 on pdp_ip1 failed for a moment")
    }

    /// A VPN that carries IPv4 while IPv6 has no route at all, on an iPhone with IPv6 of its own, like
    /// Shadowrocket (#473): no route is an answer once it has held for 10 s over two checks or more, with
    /// IPv4 in the same tunnel each time. Until then, and after anything else, it counts against a VPN
    /// as before (#330).
    func testAVPNForIPv4CountsOnceIPv6HasHadNoRouteFor10Seconds() {
        var clock = ContinuousClock.now
        let watch = Interfaces.IPv6NoRouteWatch(now: { clock })
        let read = { (lines: [String], route: (String) -> Interfaces.Route) in
            Interfaces.reading(nat64: { nil }, addresses: lines, route: route, noIPv6Route: watch)
        }
        let after = { (seconds: Double) in clock = clock.advanced(by: .milliseconds(Int(seconds * 1000))) }

        XCTAssertEqual(read(Self.shadowrocket, Self.v4InTunnel), Interfaces.Reading(noIPv6Route: .waiting), "first sight")
        after(5)
        XCTAssertEqual(read(Self.shadowrocket, Self.v4InTunnel), Interfaces.Reading(noIPv6Route: .waiting), "two checks, 5 s")
        after(6)
        XCTAssertEqual(read(Self.shadowrocket, Self.v4InTunnel), Interfaces.Reading(vpn: "utun3", noIPv6Route: .counted))
        after(15)
        XCTAssertEqual(read(Self.shadowrocket, Self.v4InTunnel), Interfaces.Reading(vpn: "utun3", noIPv6Route: .counted), "it holds")

        // The carrier's IPv6 address goes and comes back within 25 s of the last check that had it:
        // still the same VPN, no new wait. Gone longer, the wait starts again.
        after(10)
        XCTAssertEqual(read(Self.shadowrocketNoIPv6, Self.v4InTunnel), Interfaces.Reading(vpn: "utun3"))
        after(10)
        XCTAssertEqual(read(Self.shadowrocketNoIPv6, Self.v4InTunnel), Interfaces.Reading(vpn: "utun3"))
        after(5)
        XCTAssertEqual(read(Self.shadowrocket, Self.v4InTunnel), Interfaces.Reading(vpn: "utun3", noIPv6Route: .counted), "back after 25 s")
        for _ in 0..<4 {
            after(10)
            XCTAssertEqual(read(Self.shadowrocketNoIPv6, Self.v4InTunnel), Interfaces.Reading(vpn: "utun3"), "a VPN as before without IPv6")
        }
        after(10)
        XCTAssertEqual(read(Self.shadowrocket, Self.v4InTunnel), Interfaces.Reading(noIPv6Route: .waiting), "back after 50 s")
    }

    /// The two IPv4 probes go through one tunnel, and only it, at every check.
    func testBothIPv4ProbesGoThroughTheSameTunnel() {
        let twoTunnels = Self.shadowrocket + ["utun5: 10.2.0.2"]
        let split = { (host: String) -> Interfaces.Route in
            host.contains(":") ? .none : .local(host == "1.1.1.1" ? "198.18.0.1" : "10.2.0.2")
        }
        let shared = Self.shadowrocket + ["utun5: 198.18.0.1"]
        for (name, lines, route) in [("split across two tunnels", twoTunnels, split),
                                     ("an address on two tunnels", shared, Self.v4InTunnel)] {
            var clock = ContinuousClock.now
            let watch = Interfaces.IPv6NoRouteWatch(now: { clock })
            for _ in 0..<4 {
                XCTAssertNil(Interfaces.reading(nat64: { nil }, addresses: lines, route: route, noIPv6Route: watch).vpn, name)
                clock = clock.advanced(by: .seconds(10))
            }
            // Counted, then the second probe moves to another tunnel.
            _ = Interfaces.reading(nat64: { nil }, addresses: twoTunnels, route: Self.v4InTunnel, noIPv6Route: watch)
            clock = clock.advanced(by: .seconds(10))
            XCTAssertEqual(Interfaces.reading(nat64: { nil }, addresses: twoTunnels, route: Self.v4InTunnel, noIPv6Route: watch).vpn, "utun3", name)
            clock = clock.advanced(by: .seconds(5))
            XCTAssertNil(Interfaces.reading(nat64: { nil }, addresses: twoTunnels, route: split, noIPv6Route: watch).vpn, "\(name): then split")
        }
    }

    /// 25 s between checks is still one run, 26 s is not.
    func testTheLongestGapIs25Seconds() {
        for (gap, counts) in [(25, true), (26, false)] {
            var clock = ContinuousClock.now
            let watch = Interfaces.IPv6NoRouteWatch(now: { clock })
            _ = Interfaces.reading(nat64: { nil }, addresses: Self.shadowrocket, route: Self.v4InTunnel, noIPv6Route: watch)
            clock = clock.advanced(by: .seconds(gap))
            XCTAssertEqual(Interfaces.reading(nat64: { nil }, addresses: Self.shadowrocket, route: Self.v4InTunnel, noIPv6Route: watch).vpn != nil,
                           counts, "\(gap) s")
        }
    }

    /// Checks close together, like the two after a network change, don't make 10 s.
    func testNoRouteInABurstOfChecksIsNotEnough() {
        var clock = ContinuousClock.now
        let watch = Interfaces.IPv6NoRouteWatch(now: { clock })
        for _ in 0..<5 {
            XCTAssertNil(Interfaces.reading(nat64: { nil }, addresses: Self.shadowrocket, route: Self.v4InTunnel, noIPv6Route: watch).vpn)
            clock = clock.advanced(by: .seconds(2))
        }
        XCTAssertEqual(Interfaces.reading(nat64: { nil }, addresses: Self.shadowrocket, route: Self.v4InTunnel, noIPv6Route: watch).vpn,
                       "utun3", "10 s over six checks")
    }

    /// Only one check alone 10 s later doesn't count, and nor does a gap longer than a round in the
    /// background (15 s, 5 s late at most): what happened in between is unknown.
    func testAGapBetweenChecksStartsTheWaitAgain() {
        var clock = ContinuousClock.now
        let watch = Interfaces.IPv6NoRouteWatch(now: { clock })
        let read = { Interfaces.reading(nat64: { nil }, addresses: Self.shadowrocket, route: Self.v4InTunnel, noIPv6Route: watch) }
        XCTAssertNil(read().vpn)
        clock = clock.advanced(by: .seconds(26))
        XCTAssertEqual(read(), Interfaces.Reading(noIPv6Route: .waiting), "26 s without a check")
        clock = clock.advanced(by: .seconds(11))
        XCTAssertEqual(read().vpn, "utun3")
        clock = clock.advanced(by: .seconds(60))
        XCTAssertEqual(read(), Interfaces.Reading(noIPv6Route: .waiting), "even once counted")
    }

    /// Anything but every IPv4 probe in one tunnel and no route for every IPv6 probe ends it, and the
    /// check where it ends finds no VPN: a route for one IPv6 probe, one that can't be read, IPv6 over
    /// cellular, IPv4 over cellular or another tunnel.
    func testAnythingElseEndsItAndStartsTheWaitAgain() {
        let oneV6InTunnel = { (host: String) -> Interfaces.Route in
            host == "2606:4700:4700::1111" ? .local("fd00::1") : host.contains(":") ? .none : .local("198.18.0.1")
        }
        let oneV6Unknown = { (host: String) -> Interfaces.Route in
            host == "2606:4700:4700::1111" ? .unknown : host.contains(":") ? .none : .local("198.18.0.1")
        }
        let v6OverCellular = { (host: String) -> Interfaces.Route in .local(host.contains(":") ? "2607:fb90:1234::5" : "198.18.0.1") }
        let v4OverCellular = { (host: String) -> Interfaces.Route in host.contains(":") ? .none : .local("10.180.2.3") }
        let otherTunnel = { (host: String) -> Interfaces.Route in host.contains(":") ? .none : .local("10.2.0.2") }
        let oneV4None = { (host: String) -> Interfaces.Route in host == "151.101.0.1" || host.contains(":") ? .none : .local("198.18.0.1") }
        let oneV4Unknown = { (host: String) -> Interfaces.Route in
            host == "151.101.0.1" ? .unknown : host.contains(":") ? .none : .local("198.18.0.1")
        }
        let twoTunnels = Self.shadowrocket + ["utun5: 10.2.0.2"]
        for (name, lines, route) in [("one IPv6 probe in the tunnel", Self.shadowrocket, oneV6InTunnel),
                                     ("one IPv4 probe with no route", Self.shadowrocket, oneV4None),
                                     ("one IPv4 probe unknown", Self.shadowrocket, oneV4Unknown),
                                     ("one IPv6 probe unknown", Self.shadowrocket, oneV6Unknown),
                                     ("IPv6 over cellular", Self.shadowrocket, v6OverCellular),
                                     ("IPv4 over cellular", Self.shadowrocket, v4OverCellular),
                                     ("another tunnel", twoTunnels, otherTunnel)] {
            var clock = ContinuousClock.now
            let watch = Interfaces.IPv6NoRouteWatch(now: { clock })
            let read = { (lines: [String], route: (String) -> Interfaces.Route) in
                Interfaces.reading(nat64: { nil }, addresses: lines, route: route, noIPv6Route: watch)
            }
            _ = read(Self.shadowrocket, Self.v4InTunnel)
            clock = clock.advanced(by: .seconds(11))
            XCTAssertEqual(read(Self.shadowrocket, Self.v4InTunnel).vpn, "utun3", name)
            clock = clock.advanced(by: .seconds(5))
            XCTAssertNil(read(lines, route).vpn, name)
            clock = clock.advanced(by: .seconds(5))
            XCTAssertEqual(read(twoTunnels, Self.v4InTunnel), Interfaces.Reading(noIPv6Route: .waiting), "\(name): waits again")
        }
    }

    /// No route for IPv6 seen while IPv4 went over cellular, before a VPN came up, or while the iPhone
    /// had no IPv6 of its own, counts for nothing: the wait starts when the VPN shape is first seen
    /// with IPv6 of the iPhone's own.
    func testNoRouteFromBeforeCountsForNothing() {
        var clock = ContinuousClock.now
        let watch = Interfaces.IPv6NoRouteWatch(now: { clock })
        let read = { (lines: [String], route: (String) -> Interfaces.Route) in
            Interfaces.reading(nat64: { nil }, addresses: lines, route: route, noIPv6Route: watch)
        }
        let v4OverCellular = { (host: String) -> Interfaces.Route in host.contains(":") ? .none : .local("10.180.2.3") }
        for _ in 0..<3 {
            XCTAssertNil(read(Self.shadowrocket, v4OverCellular).vpn, "no VPN yet")
            clock = clock.advanced(by: .seconds(10))
        }
        XCTAssertEqual(read(Self.shadowrocket, Self.v4InTunnel), Interfaces.Reading(noIPv6Route: .waiting), "the VPN just came up")

        let fresh = Interfaces.IPv6NoRouteWatch(now: { clock })
        for _ in 0..<3 {
            XCTAssertEqual(Interfaces.reading(nat64: { nil }, addresses: Self.shadowrocketNoIPv6, route: Self.v4InTunnel, noIPv6Route: fresh),
                           Interfaces.Reading(vpn: "utun3"), "no IPv6 of its own: a VPN as before")
            clock = clock.advanced(by: .seconds(10))
        }
        XCTAssertEqual(Interfaces.reading(nat64: { nil }, addresses: Self.shadowrocket, route: Self.v4InTunnel, noIPv6Route: fresh),
                       Interfaces.Reading(noIPv6Route: .waiting), "the carrier's IPv6 just came")
    }

    /// Shadowrocket on an iPhone with IPv4 and IPv6 on cellular: its tunnel has IPv4 and only a ULA.
    private static let shadowrocket = ["pdp_ip0: 10.180.2.3", "pdp_ip0: 2607:fb90:1234::5", "pdp_ip0: fe80::1%pdp_ip0",
                                       "utun3: 198.18.0.1", "utun3: fd00::1"]
    private static let shadowrocketNoIPv6 = ["pdp_ip0: 10.180.2.3", "pdp_ip0: fe80::1%pdp_ip0", "utun3: 198.18.0.1", "utun3: fd00::1"]
    /// The devices' traffic goes out over a Wi-Fi when the internet's route leaves from this iPhone's
    /// address there, and not when it leaves from cellular's or a VPN's.
    func testTheInternetLeavesFromTheWiFiAddress() {
        let wifi = "192.168.8.2"
        func leaves(_ route: (String) -> Interfaces.Route) -> Bool { Interfaces.internetLeaves(from: wifi, route: route) }
        XCTAssertTrue(leaves { $0.contains(":") ? .none : .local(wifi) })
        XCTAssertFalse(leaves { _ in .local("10.44.1.2") }, "cellular")
        XCTAssertFalse(leaves { $0.contains(":") ? .none : .local("198.18.0.1") }, "a VPN")
        XCTAssertFalse(leaves { _ in .none })
        XCTAssertFalse(leaves { _ in .unknown })
        // A DNS app's tunnel can carry one probe's address alone: the rest still goes over the Wi-Fi.
        XCTAssertTrue(leaves { $0 == "1.1.1.1" ? .local("198.18.0.1") : .local(wifi) })
    }

    private static func v4InTunnel(_ host: String) -> Interfaces.Route { host.contains(":") ? .none : .local("198.18.0.1") }

    func testWhatTheScreensSay() {
        XCTAssertEqual(VPNText.now(vpn: true, onlyFamily: nil, onlyThroughVPN: false), "Through a VPN")
        XCTAssertEqual(VPNText.now(vpn: false, onlyFamily: nil, onlyThroughVPN: false), "No VPN")
        XCTAssertEqual(VPNText.now(vpn: false, onlyFamily: .ipv4, onlyThroughVPN: false), "VPN for IPv4 only")
        XCTAssertEqual(VPNText.now(vpn: false, onlyFamily: .ipv6, onlyThroughVPN: false), "VPN for IPv6 only")
        XCTAssertEqual(VPNText.blocked(onlyFamily: nil),
                       "No device gets through until a VPN is on. Turn your VPN on, or turn off Only share through a VPN in Settings.")
        XCTAssertEqual(VPNText.blocked(onlyFamily: .ipv4),
                       "This iPhone's IPv6 goes around it, so no device gets through. Turn on IPv6 in your VPN, or turn off Only share through a VPN in Settings.")
    }

    /// Settings > VPN > Now says the effect where the switch is turned on (M8), in the Live Activity's words.
    func testNowSaysTheDevicesAreKeptOutWhileTheSwitchIsOn() {
        XCTAssertEqual(VPNText.now(vpn: false, onlyFamily: nil, onlyThroughVPN: true), "No VPN, devices kept out")
        XCTAssertEqual(VPNText.now(vpn: false, onlyFamily: .ipv4, onlyThroughVPN: true), "VPN for IPv4 only, devices kept out")
        XCTAssertEqual(VPNText.now(vpn: true, onlyFamily: nil, onlyThroughVPN: true), "Through a VPN", "a VPN lets them through")
    }

    /// The status card's line under "Devices kept out" (H1).
    func testTheKeptOutLineSaysWhichVPNIsMissing() {
        XCTAssertEqual(VPNText.keptOutLine(onlyFamily: nil), "No VPN is on")
        XCTAssertEqual(VPNText.keptOutLine(onlyFamily: .ipv4), "Your VPN carries only IPv4")
        XCTAssertEqual(VPNText.keptOutLine(onlyFamily: .ipv6), "Your VPN carries only IPv6")
    }
}

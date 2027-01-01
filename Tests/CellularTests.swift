import XCTest
@testable import TetherCore

/// Cellular data while sharing on a Wi-Fi network (#507), what it's decided by: the VPN reading for
/// pinning, the cellular interface and the precedence between them.
final class CellularUseTests: XCTestCase {
    private typealias Route = Interfaces.Route

    /// An iPhone on Wi-Fi with 5G, as measured: it has utun and ipsec interfaces, some with global
    /// addresses, VPN or no VPN.
    private let interfaces = [
        "en0: 192.168.1.20", "en0: fe80::1%en0", "pdp_ip0: 10.180.2.3", "pdp_ip0: 2607:fb90:1234::5",
        "utun0: fe80::2%utun0", "utun1: 2607:fb90:9999::1", "utun6: fe80::6%utun6", "ipsec0: 2607:fb90:8888::1",
    ]

    /// The check page's cache goes by what leaves through which tunnel (#524): the ones that
    /// make `pinReading` see a VPN.
    func testTheTunnelsTheInternetLeavesThroughAreTheOnesPinReadingSees() {
        let interfaces = ["pdp_ip0: 10.20.30.40", "en0: 192.168.1.5", "utun4: 10.2.0.2", "ipsec0: 10.3.0.2"]
        func both(_ route: @escaping (String) -> Interfaces.Route) -> (Set<String>, Interfaces.PinReading) {
            (Interfaces.tunnels(nat64: { nil }, addresses: interfaces, route: route), Interfaces.pinReading(addresses: interfaces, route: route))
        }
        let none = both { _ in .local("10.20.30.40") }
        XCTAssertEqual(none.0, [])
        XCTAssertEqual(none.1, .clear)
        let split = both { $0 == "1.1.1.1" ? .local("10.2.0.2") : $0 == "151.101.0.1" ? .local("10.3.0.2") : .local("10.20.30.40") }
        XCTAssertEqual(split.0, ["1.1.1.1 utun4 10.2.0.2", "151.101.0.1 ipsec0 10.3.0.2"])
        XCTAssertEqual(split.1, .detected)
        // A split VPN that moves from one address to another stays on the same tunnel.
        let moved = ["1.1.1.1", "151.101.0.1"].map { carried in both { $0 == carried ? .local("10.2.0.2") : .local("10.20.30.40") }.0 }
        XCTAssertNotEqual(moved[0], moved[1])
        XCTAssertEqual(both { _ in .unknown }.0, [])
    }

    /// On an IPv6-only carrier, a VPN can carry the prefix IPv4 leaves through and nothing else.
    func testATunnelThatCarriesOnlyTheCarriersNAT64IsOneToo() {
        let interfaces = ["pdp_ip0: 2607:fb90:1234::5", "pdp_ip0: 10.20.30.40", "utun4: fd00::2"]
        func tunnels(ipv4: Interfaces.Route = .none, nat64: String?) -> Set<String> {
            Interfaces.tunnels(nat64: { nat64 }, addresses: interfaces) {
                $0.contains(":") ? .local($0.hasPrefix("2607:7700:0:1") ? "fd00::2" : "2607:fb90:1234::5") : ipv4
            }
        }
        let found = tunnels(nat64: "2607:7700:0:1::/96")
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(found.first?.hasSuffix(" utun4 fd00::2") ?? false, "\(found)")
        XCTAssertEqual(tunnels(nat64: "64:ff9b::/96"), [], "around it")
        XCTAssertEqual(tunnels(nat64: ""), [], "still looked up")
        XCTAssertEqual(tunnels(ipv4: .local("10.20.30.40"), nat64: "2607:7700:0:1::/96"), [], "IPv4 has a route, so it's not used")
    }

    private func reading(_ addresses: [String]? = nil, ipv4: Route, ipv6: Route) -> Interfaces.PinReading {
        Interfaces.pinReading(addresses: addresses ?? interfaces) { $0.contains(":") ? ipv6 : ipv4 }
    }

    /// Measured with the VPN on: both IPv4 probes leave on utun4, and this Wi-Fi has no IPv6 route.
    func testTheMeasuredVPNIsDetected() {
        XCTAssertEqual(reading(interfaces + ["utun4: 198.18.0.1"], ipv4: .local("198.18.0.1"), ipv6: .none), .detected)
    }

    /// Measured with it off: utun4 is gone, the other tunnels stay, and IPv4 leaves on the Wi-Fi.
    func testTheSameIPhoneWithTheVPNOffIsClear() {
        XCTAssertEqual(reading(ipv4: .local("192.168.1.20"), ipv6: .none), .clear)
    }

    func testRoutesOnCellularAreClear() {
        XCTAssertEqual(reading(ipv4: .local("10.180.2.3"), ipv6: .local("2607:fb90:1234::5")), .clear)
        XCTAssertEqual(reading(["pdp_ip0: 2607:fb90:1234::5", "pdp_ip0: 192.0.0.2"], ipv4: .none, ipv6: .local("2607:fb90:1234::5")), .clear, "IPv6 only")
    }

    func testAnyOneProbeThroughATunnelIsDetected() {
        for probe in Interfaces.internetProbes {
            for (tunnel, address) in [("utun4", "10.2.0.2"), ("ipsec3", "10.3.0.2")] {
                let found = Interfaces.pinReading(addresses: interfaces + ["\(tunnel): \(address)"]) {
                    $0 == probe ? .local(address) : .local("192.168.1.20")
                }
                XCTAssertEqual(found, .detected, "\(probe) on \(tunnel)")
            }
        }
        let both = interfaces + ["utun4: 10.2.0.2", "utun5: 10.2.0.2"]
        XCTAssertEqual(reading(both, ipv4: .local("10.2.0.2"), ipv6: .none), .detected, "on two tunnels and nothing else")
        XCTAssertEqual(reading(interfaces + ["utun4: 10.2.0.2"], ipv4: .local("10.2.0.2"), ipv6: .unknown), .detected,
                       "whatever isn't known of the rest")
    }

    func testAnythingNotPositivelyOnWiFiOrCellularIsUnknown() {
        let onWiFi = Route.local("192.168.1.20")
        XCTAssertEqual(reading(ipv4: onWiFi, ipv6: .unknown), .unknown, "a route nothing is known about")
        XCTAssertEqual(reading(ipv4: .unknown, ipv6: .unknown), .unknown)
        XCTAssertEqual(reading(ipv4: .none, ipv6: .none), .unknown, "no route at all")
        XCTAssertEqual(reading([], ipv4: .none, ipv6: .none), .unknown, "no address and no route")
        for probe in Interfaces.internetProbes {
            XCTAssertEqual(Interfaces.pinReading(addresses: interfaces) { $0 == probe ? .local("10.9.9.9") : onWiFi }, .unknown,
                           "only \(probe) on an address no interface has")
        }
        XCTAssertEqual(reading(ipv4: .none, ipv6: .local("2607:fb90:1234::5")), .unknown,
                       "IPv4 with no route for a moment, as when the network changes, could be a VPN's")
        XCTAssertEqual(reading(ipv4: .local("10.9.9.9"), ipv6: .none), .unknown, "an address on no interface")
        XCTAssertEqual(reading(interfaces + ["bridge100: 172.20.10.1"], ipv4: .local("172.20.10.1"), ipv6: .none), .unknown)
        for other in ["utun4", "pdp_ip0", "en2"] {
            XCTAssertEqual(reading(interfaces + ["\(other): 192.168.1.20"], ipv4: onWiFi, ipv6: .none), .unknown,
                           "the address is on en0 and \(other)")
        }
    }

    func testTheCellularInterfaceIsTheOneThePathNames() {
        XCTAssertEqual(CellularUse.interface(satisfied: true, indices: [3]), 3)
        XCTAssertEqual(CellularUse.interface(satisfied: true, indices: [3, 3, 3]), 3, "iOS can list one twice")
        XCTAssertNil(CellularUse.interface(satisfied: true, indices: [3, 4]), "two data lines: neither")
        XCTAssertNil(CellularUse.interface(satisfied: true, indices: []))
        XCTAssertNil(CellularUse.interface(satisfied: false, indices: [3]))
        XCTAssertNil(CellularUse.interface(satisfied: true, indices: [0]), "0 is no interface")
    }

    func testThePrecedence() {
        for onWiFi in [false, true] {
            for useCellular in [false, true] {
                for onlyThroughVPN in [false, true] {
                    for vpn in [Interfaces.PinReading.detected, .unknown, .clear] {
                        for cellular in [UInt32(3), nil] {
                            var read = false
                            let use = CellularUse(onWiFi: onWiFi, useCellular: useCellular, onlyThroughVPN: onlyThroughVPN,
                                                  vpn: { read = true; return vpn }, cellular: cellular)
                            let expected: CellularUse = if !onWiFi || !useCellular {
                                .off
                            } else if onlyThroughVPN {
                                .onlyThroughVPN
                            } else if vpn == .detected {
                                .vpn
                            } else if vpn == .unknown {
                                .unknownVPN
                            } else if let cellular {
                                .cellular(cellular)
                            } else {
                                .noCellular
                            }
                            let row = "Wi-Fi \(onWiFi), switch \(useCellular), only VPN \(onlyThroughVPN), \(vpn), \(String(describing: cellular))"
                            XCTAssertEqual(use, expected, row)
                            XCTAssertEqual(read, onWiFi && useCellular && !onlyThroughVPN, "routes are read only when they decide: \(row)")
                        }
                    }
                }
            }
        }
    }

    func testEachStateSaysWhereTheDevicesGo() {
        let vpn = "A VPN is on, so devices follow this iPhone's internet connection."
        let lines: [(CellularUse, String?)] = [
            (.off, nil),
            (.cellular(3), "Devices use this iPhone's cellular data."),
            (.vpn, vpn),
            (.onlyThroughVPN, vpn),
            (.unknownVPN, "Tether couldn't check for a VPN, so devices follow this iPhone's internet connection and may use the Wi-Fi."),
            (.noCellular, "Cellular data isn't available, so devices have no internet through Tether."),
        ]
        for (use, line) in lines {
            XCTAssertEqual(CellularText.state(use, keptOut: false), line, "\(use)")
        }
    }

    /// Kept out, by Only share through a VPN or the total limit, the status card says why, and no
    /// line here says where their traffic goes.
    func testKeptOutDevicesGetNoLine() {
        for use in [CellularUse.off, .onlyThroughVPN, .vpn, .unknownVPN, .cellular(3), .noCellular] {
            XCTAssertNil(CellularText.state(use, keptOut: true), "\(use)")
        }
    }

    func testTheSwitchSaysWhatItDoesAndWhatItCant() {
        XCTAssertEqual(Copy.useCellularSetting, "Use cellular data")
        XCTAssertEqual(CellularText.help, "Uses this iPhone's cellular data even when the Wi-Fi has internet. Your carrier's data charges apply. A VPN stays in use, but Tether can't notice every VPN, or one the instant it starts.")
    }

    /// With cellular data used, the Wi-Fi's own internet isn't what the devices get.
    func testTheQuestionSaysTheWiFisInternetIsUsedOnlyWithoutCellularData() {
        XCTAssertEqual(CellularText.devices(0, cellularOnly: false),
                       "The devices you add can use this iPhone's cellular data. If the Wi-Fi has its own internet, they use that instead.")
        XCTAssertEqual(CellularText.devices(2, cellularOnly: false),
                       "Your 2 devices can use this iPhone's cellular data. If the Wi-Fi has its own internet, they use that instead.")
        XCTAssertEqual(CellularText.devices(1, cellularOnly: false),
                       "Your device can use this iPhone's cellular data. If the Wi-Fi has its own internet, it uses that instead.")
        XCTAssertEqual(CellularText.devices(0, cellularOnly: true), "The devices you add can use this iPhone's cellular data.")
        XCTAssertEqual(CellularText.devices(1, cellularOnly: true), "Your device can use this iPhone's cellular data.")
        XCTAssertEqual(CellularText.devices(2, cellularOnly: true), "Your 2 devices can use this iPhone's cellular data.")
    }

    /// Only the pin and the block take the devices' traffic off the iPhone's own route.
    func testOnlyCellularAndNoneLeaveTheIPhonesRoute() {
        XCTAssertEqual([CellularUse.off, .onlyThroughVPN, .vpn, .unknownVPN, .cellular(3), .noCellular].map(\.leavesItsRoute),
                       [false, false, false, false, true, true])
    }

    func testEachUsesItsRoute() {
        XCTAssertEqual(CellularUse.off.route, .off)
        XCTAssertEqual(CellularUse.onlyThroughVPN.route, .follow)
        XCTAssertEqual(CellularUse.vpn.route, .follow)
        XCTAssertEqual(CellularUse.unknownVPN.route, .follow)
        XCTAssertEqual(CellularUse.cellular(3).route, .pin(3))
        XCTAssertEqual(CellularUse.noCellular.route, .blocked)
    }
}

/// And what `HotspotSession` tells the server by it, with a fake server, networks, routes and clocks.
@MainActor
final class CellularSessionTests: XCTestCase {
    private var server: FakeServer!
    private var session: HotspotSession!
    private var devices: WireGuardDevices!
    private var address: String?
    private var networks: [WiFiNetwork] = []
    private var useCellular = true
    private var onlyThroughVPN = false
    private var vpn: String?
    private var pin = Interfaces.PinReading.clear
    private var dataLine: String? = "0000000100000001"
    private var instant = ContinuousClock.now
    private var leavesFrom: String?
    private var logged: [String] = []
    private var watched: [Bool] = []

    private let network = WiFiNetwork(name: "en0", index: 14, address: "192.168.8.2", prefixLength: 24)
    private let path = WiFiPath(name: "en0", index: 14, gateways: ["192.168.8.1"])
    private let lease = HotspotSession.egressLease

    private func makeSession(sceneActive: Bool = true, saved: WireGuardSetup? = nil) {
        server = FakeServer()
        let secrets = FlakySecrets()
        secrets.data = saved.flatMap { try? JSONEncoder().encode($0) }
        devices = WireGuardDevices(secrets: secrets)
        session = HotspotSession(devices: devices, server: server, keepAlive: FakeSound(), page: FakePage(),
                                 sceneActive: sceneActive, hotspotAddress: { [unowned self] in address },
                                 internetVPN: { [unowned self] in Interfaces.Reading(vpn: vpn) },
                                 internetLeaves: { [unowned self] in leavesFrom == $0 },
                                 onlyThroughVPN: { [unowned self] in onlyThroughVPN },
                                 useCellular: { [unowned self] in useCellular }, pinReading: { [unowned self] in pin },
                                 dataLine: { [unowned self] in dataLine },
                                 wifiNetworks: { [unowned self] in networks }, clock: { [unowned self] in instant },
                                 log: { [unowned self] in logged.append($0) })
        session.onCellularWatch = { [unowned self] in watched.append($0) }
    }

    private func join() {
        networks = [network]
        session.wifiPathChanged(path)
    }

    private func share(file: StaticString = #filePath, line: UInt = #line) throws {
        join()
        XCTAssertTrue(session.approveWiFi(try XCTUnwrap(session.wifiOffer, file: file, line: line)), file: file, line: line)
    }

    /// With the switch on and cellular on interface 3.
    private func sharePinned(file: StaticString = #filePath, line: UInt = #line) throws {
        makeSession()
        session.cellularPathChanged(3)
        try share(file: file, line: line)
        XCTAssertEqual(session.cellularUse, .cellular(3), file: file, line: line)
    }

    private var routes: [EgressRoute] { server.egress.map(\.route) }
    private var cellularLines: [String] { logged.filter { $0.hasPrefix("cellular data:") } }

    func testWithTheSwitchOffTheServerStartsUnboundAndHearsNothingMore() throws {
        useCellular = false
        makeSession()
        session.cellularPathChanged(3)
        try share()
        let start = try XCTUnwrap(server.lastWiFi?.egress)
        XCTAssertEqual(start.route, .off)
        XCTAssertNil(start.deadline, "off needs none")
        XCTAssertGreaterThan(start.run, 0)
        XCTAssertGreaterThan(start.generation, 0)
        XCTAssertEqual(session.cellularUse, .off)
        let renewals = server.renewals
        session.cellularPathChanged(4)
        session.cellularPathChanged(nil)
        XCTAssertEqual(server.renewals, renewals, "nor is anything else looked at")
        session.checkVPN()
        session.watch()
        session.checkCellular()
        XCTAssertEqual(server.egress, [])
        XCTAssertFalse(session.watchesCellular)
        XCTAssertEqual(watched, [])
        XCTAssertEqual(cellularLines, [])
    }

    func testTheHotspotTakesNoDecision() {
        makeSession()
        session.cellularPathChanged(3)
        address = "172.20.10.1"
        session.watch()
        session.checkCellular()
        XCTAssertTrue(session.running)
        XCTAssertNil(server.lastWiFi)
        XCTAssertEqual(server.egress, [])
        XCTAssertEqual(session.cellularUse, .off)
        XCTAssertFalse(session.watchesCellular)
    }

    func testAStartOnWiFiIsPinnedBeforeAnyDeviceIsLetIn() throws {
        try sharePinned()
        let start = try XCTUnwrap(server.lastWiFi?.egress)
        XCTAssertEqual(start.route, .pin(3))
        XCTAssertEqual(start.deadline, instant + lease)
        XCTAssertEqual(server.egress, [])
        XCTAssertTrue(session.watchesCellular)
        XCTAssertEqual(watched, [true])
        XCTAssertEqual(cellularLines, ["cellular data: devices use it"])
    }

    func testAStartFollowsAVPNAndBlocksWithoutCellular() throws {
        for (reading, cellular, use, route) in [
            (Interfaces.PinReading.detected, UInt32(3), CellularUse.vpn, EgressRoute.follow),
            (.unknown, 3, .unknownVPN, .follow),
            (.clear, nil, .noCellular, .blocked),
        ] as [(Interfaces.PinReading, UInt32?, CellularUse, EgressRoute)] {
            pin = reading
            makeSession()
            session.cellularPathChanged(cellular)
            try share()
            XCTAssertEqual(server.lastWiFi?.egress?.route, route)
            XCTAssertEqual(session.cellularUse, use)
            XCTAssertTrue(session.sharing, "sharing stays up")
        }
    }

    func testOnlyShareThroughAVPNWins() throws {
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "iPad")
        makeSession(saved: saved)
        session.cellularPathChanged(3)
        try share()
        onlyThroughVPN = true
        session.checkVPN() // turned on with no VPN
        XCTAssertEqual(routes, [.follow])
        XCTAssertEqual(session.cellularUse, .onlyThroughVPN)
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [.byYou])
        vpn = "utun5"
        pin = .clear
        session.checkVPN()
        XCTAssertEqual(routes, [.follow, .follow], "never pinned under that rule")
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [nil])
    }

    /// Turned on with a VPN already on, while the server still goes by cellular data: nobody is let
    /// through until it says it follows the iPhone's route, or they'd go around the VPN.
    func testOnlyShareThroughAVPNWaitsForTheRouteToChange() throws {
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "iPad")
        makeSession(saved: saved)
        session.cellularPathChanged(3)
        try share()
        session.checkVPN()
        server.holdEgress = true
        session.checkCellular() // a renewal of cellular data, not answered yet
        onlyThroughVPN = true
        vpn = "utun5"
        session.checkVPN()
        XCTAssertEqual(server.egress.last?.route, .follow)
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [.byYou])
        session.dnsChanged()
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [.byYou], "whatever else changes")
        server.answerEgress()
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [nil])
        XCTAssertEqual(server.starts.count, 1, "no restart")
    }

    func testARefusalWhileWaitingForTheRouteLetsDevicesInAfterTheRestart() throws {
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "iPad")
        makeSession(saved: saved)
        session.cellularPathChanged(3)
        try share()
        session.checkVPN()
        server.holdEgress = true
        server.egressError = "no"
        onlyThroughVPN = true
        vpn = "utun5"
        session.checkVPN()
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [.byYou])
        server.answerEgress()
        XCTAssertEqual(server.starts.count, 2)
        XCTAssertEqual(server.lastWiFi?.egress?.route, .follow)
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [nil])
    }

    func testTheSwitchCountsAtOnce() throws {
        useCellular = false
        makeSession()
        session.cellularPathChanged(3)
        try share()
        useCellular = true
        session.checkCellular()
        XCTAssertEqual(routes, [.pin(3)])
        XCTAssertEqual(session.cellularUse, .cellular(3))
        XCTAssertTrue(session.watchesCellular)
        useCellular = false
        session.checkCellular()
        XCTAssertEqual(routes, [.pin(3), .off])
        XCTAssertNil(server.egress.last?.deadline)
        XCTAssertEqual(session.cellularUse, .off)
        XCTAssertFalse(session.watchesCellular)
        session.checkCellular()
        session.watch()
        XCTAssertEqual(server.egress.count, 2, "nothing more once it's off")
        XCTAssertEqual(watched, [true, false])
        XCTAssertEqual(server.starts.count, 1, "no restart")
    }

    func testEachCheckRenewsWithAGenerationThatOnlyGrows() throws {
        try sharePinned()
        let start = try XCTUnwrap(server.lastWiFi?.egress)
        for _ in 0..<3 {
            instant += HotspotSession.cellularCheck
            session.checkCellular()
            XCTAssertEqual(server.egress.last?.deadline, instant + lease)
        }
        XCTAssertEqual(routes, [.pin(3), .pin(3), .pin(3)])
        XCTAssertEqual(server.egress.map(\.run), [start.run, start.run, start.run])
        let generations = [start.generation] + server.egress.map(\.generation)
        XCTAssertEqual(generations, generations.sorted())
        XCTAssertEqual(Set(generations).count, generations.count)
        XCTAssertEqual(cellularLines.count, 1, "a renewal is no news")
    }

    func testTheWatcherRenewsInTheBackground() throws {
        try sharePinned()
        session.leftScreen()
        session.enteredBackground()
        session.watch()
        XCTAssertEqual(routes, [.pin(3)])
        pin = .detected
        session.watch()
        XCTAssertEqual(routes, [.pin(3), .follow])
    }

    /// On screen every round looks for a VPN again, not only when iOS says the network changed. Off
    /// screen, with nothing hanging on it, only the first does.
    func testAVPNIsSeenByTheNextRoundOnScreenOnly() {
        makeSession()
        session.syncWithHotspot()
        XCTAssertNil(session.vpnInterface)
        vpn = "utun5"
        session.syncWithHotspot()
        XCTAssertEqual(session.vpnInterface, "utun5")
        session.leftScreen()
        vpn = nil
        session.syncWithHotspot()
        XCTAssertEqual(session.vpnInterface, "utun5", "not looked at")

        vpn = "utun6"
        makeSession(sceneActive: false)
        session.syncWithHotspot()
        XCTAssertEqual(session.vpnInterface, "utun6", "the first round looks")
    }

    /// Once sharing stops nothing says cellular data, and iOS isn't asked about it any more.
    func testStoppingForgetsCellular() throws {
        try sharePinned()
        session.stopWiFi()
        XCTAssertEqual(session.cellularUse, .off)
        XCTAssertFalse(session.watchesCellular)
        XCTAssertEqual(watched.last, false)
    }

    func testAChangeSeenByAnyEventIsToldAndLoggedOnce() throws {
        try sharePinned()
        pin = .detected
        session.checkVPN() // the path monitor's
        session.checkCellular()
        XCTAssertEqual(routes, [.follow, .follow])
        pin = .unknown
        session.cameOnScreen()
        XCTAssertEqual(session.cellularUse, .unknownVPN)
        pin = .clear
        session.cellularPathChanged(nil)
        XCTAssertEqual(routes.last, .blocked)
        XCTAssertEqual(session.cellularUse, .noCellular)
        session.cellularPathChanged(3)
        XCTAssertEqual(routes.last, .pin(3))
        XCTAssertEqual(cellularLines, [
            "cellular data: devices use it",
            "cellular data: a VPN is on, so devices follow this iPhone's connection",
            "cellular data: can't tell whether a VPN is on, so devices follow this iPhone's connection, which can be the Wi-Fi",
            "cellular data: none, so devices have no internet through Tether",
            "cellular data: devices use it",
        ])
        XCTAssertFalse(logged.contains { $0.contains("0000000100000001") }, "no SIM details")
        XCTAssertFalse(cellularLines.contains { $0.contains(".") && $0.contains("192") }, "no addresses")
    }

    /// A SIM swap can give the new line the old one's interface index, which is the same route to the
    /// server: blocked first ends what the old line had open.
    func testAnotherDataLineOnTheSameInterfaceIsBlockedFirst() throws {
        try sharePinned()
        dataLine = "0000000100000002"
        session.cellularPathChanged(3)
        XCTAssertEqual(routes, [.blocked, .pin(3)])
        XCTAssertLessThan(server.egress.first?.generation ?? 0, server.egress.last?.generation ?? 0)
        XCTAssertEqual(session.cellularUse, .cellular(3))
        session.checkCellular()
        XCTAssertEqual(routes, [.blocked, .pin(3), .pin(3)], "once")
        XCTAssertEqual(cellularLines.last, "cellular data: the data line changed, opening connections again")
    }

    func testAnotherDataLineMattersOnlyWhilePinned() throws {
        try sharePinned()
        pin = .detected
        session.checkCellular()
        dataLine = "0000000100000002"
        session.checkCellular()
        pin = .clear
        session.checkCellular() // a change of route, which ends everything anyway
        XCTAssertEqual(routes, [.follow, .follow, .pin(3)])
    }

    /// A VPN found after a check that couldn't tell is the same route to the server, but what was opened
    /// meanwhile can be on the Wi-Fi, around the VPN: blocked first ends it.
    func testAVPNFoundLateEndsWhatWasOpenedBefore() throws {
        try sharePinned()
        pin = .unknown
        session.checkCellular()
        pin = .detected
        session.checkCellular()
        XCTAssertEqual(routes, [.follow, .blocked, .follow])
        XCTAssertEqual(server.egress.map(\.generation), server.egress.map(\.generation).sorted())
        XCTAssertEqual(session.cellularUse, .vpn)
        session.checkCellular()
        XCTAssertEqual(routes, [.follow, .blocked, .follow, .follow], "once")
    }

    func testTheSwitchTurnedOnWithAVPNEndsWhatWasOpenedBefore() throws {
        useCellular = false
        makeSession()
        session.cellularPathChanged(3)
        try share()
        useCellular = true
        pin = .detected
        session.checkCellular()
        XCTAssertEqual(routes, [.blocked, .follow])
    }

    func testARefusedChangeStartsTheServerAgain() throws {
        try sharePinned()
        let run = try XCTUnwrap(server.lastWiFi?.egress?.run)
        server.egressError = "that decision ran out"
        pin = .detected
        session.checkCellular()
        XCTAssertEqual(server.stops, 1, "never left going the old way")
        XCTAssertEqual(server.starts.count, 2)
        XCTAssertEqual(server.lastWiFi?.egress?.route, .follow)
        XCTAssertGreaterThan(try XCTUnwrap(server.lastWiFi?.egress?.run), run)
        XCTAssertTrue(session.sharing)
        XCTAssertTrue(logged.contains("cellular data: the server refused a change, starting it again: that decision ran out"))
    }

    func testAServerThatCantStartAgainStaysStoppedUntilItCan() throws {
        try sharePinned()
        server.egressError = "no"
        server.startError = FakePage.Failure()
        pin = .detected
        session.checkCellular()
        XCTAssertFalse(server.running)
        XCTAssertFalse(session.watchesCellular)
        XCTAssertEqual(session.cellularUse, .off)
        server.egressError = nil
        server.startError = nil
        session.watch()
        XCTAssertTrue(server.running)
        XCTAssertEqual(server.lastWiFi?.egress?.route, .follow)
        XCTAssertTrue(session.watchesCellular)
    }

    func testARefusalFromAnEarlierRunIsDropped() throws {
        try sharePinned()
        server.holdEgress = true
        server.egressError = "too late"
        session.checkCellular()
        // Another network meanwhile, and a new run.
        networks = []
        session.wifiPathChanged(nil)
        server.egressError = nil
        try share()
        let starts = server.starts.count, stops = server.stops
        server.answerEgress()
        XCTAssertEqual(server.starts.count, starts)
        XCTAssertEqual(server.stops, stops)
        XCTAssertTrue(server.running)
    }

    func testARefusalAfterSharingStoppedStartsNothing() throws {
        try sharePinned()
        server.holdEgress = true
        server.egressError = "too late"
        session.checkCellular()
        session.stopWiFi()
        server.answerEgress()
        XCTAssertFalse(server.running)
        XCTAssertEqual(server.starts.count, 1)
    }

    func testARestartHasANewRunAndALaterGeneration() throws {
        try sharePinned()
        session.checkCellular()
        let before = try XCTUnwrap(server.egress.last)
        session.stopWiFi()
        XCTAssertEqual(session.cellularUse, .off)
        XCTAssertFalse(session.watchesCellular)
        try share()
        let start = try XCTUnwrap(server.lastWiFi?.egress)
        XCTAssertGreaterThan(start.run, before.run)
        XCTAssertGreaterThan(start.generation, before.generation)
        XCTAssertEqual(watched, [true, false, true])
    }

    /// The iPhone's internet goes out over the Wi-Fi, but the devices' doesn't while it's pinned to
    /// cellular data or blocked, so the screen doesn't say it does.
    func testTheInternetOverWiFiIsNotSaidWhileTheDevicesDontGoThatWay() throws {
        leavesFrom = network.address
        try sharePinned()
        XCTAssertFalse(session.internetOverWiFi, "cellular data")
        session.cellularPathChanged(nil)
        XCTAssertEqual(session.cellularUse, .noCellular)
        XCTAssertFalse(session.internetOverWiFi, "no internet at all")
        pin = .unknown
        session.checkCellular()
        XCTAssertTrue(session.internetOverWiFi, "the iPhone's route again")
        pin = .clear
        session.cellularPathChanged(3)
        XCTAssertFalse(session.internetOverWiFi)
        useCellular = false
        session.checkCellular()
        XCTAssertTrue(session.internetOverWiFi, "the switch off")
    }

    /// The Wi-Fi approval comes first: a server on a network left while Tether was suspended is told nothing.
    func testAnEndedApprovalIsToldNothing() throws {
        try sharePinned()
        instant += HotspotSession.wifiGap + .seconds(1)
        session.checkCellular()
        XCTAssertEqual(server.egress, [])
        XCTAssertFalse(server.running)
        XCTAssertFalse(session.watchesCellular)
    }
}

import XCTest
@testable import TetherCore

/// `HotspotSession` sharing on a Wi-Fi network: the offer, the approval and every way it ends, and
/// what that mode leaves out. Fake server, page, sound, networks and clocks, see `HotspotSessionTests`.
@MainActor
final class WiFiModeTests: XCTestCase {
    private let hotspot = "172.20.10.1"
    private let carrier6 = "2600:1009:b1b2:c3d4::1"

    private var server: FakeServer!
    private var sound: FakeSound!
    private var page: FakePage!
    private var devices: WireGuardDevices!
    private var session: HotspotSession!
    private var knocker: FakeKnocker!
    private var names: FakeHostName?
    private var address: String?
    private var networks: [WiFiNetwork] = []
    private var ipv6Only = false
    private var idleAfter = IdleStop.After.never
    private var batteryLevel = LowBatteryStop.Level.never
    private var battery = LowBatteryStop.Battery.unknown
    private var dns = DNSChoice.Upstream.servers(["1.1.1.1", "1.0.0.1"])
    private var blockLocal = false
    private var vpn: String?
    /// This iPhone's address the internet's route leaves from.
    private var leavesFrom = "10.44.1.2"
    private var onlyThroughVPN = false
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var instant = ContinuousClock.now
    /// Run once, the next time the DNS choice is read.
    private var onDNS: (() -> Void)?

    private let network = WiFiNetwork(name: "en0", index: 14, address: "192.168.8.2", prefixLength: 24)
    private let path = WiFiPath(name: "en0", index: 14, gateways: ["192.168.8.1"])

    private func makeSession(sceneActive: Bool = true, saved: WireGuardSetup? = nil) {
        server = FakeServer()
        sound = FakeSound()
        page = FakePage()
        let secrets = FlakySecrets()
        secrets.data = saved.flatMap { try? JSONEncoder().encode($0) }
        devices = WireGuardDevices(secrets: secrets)
        knocker = FakeKnocker()
        session = HotspotSession(devices: devices, server: server, keepAlive: sound, page: page,
                                 sceneActive: sceneActive, hotspotAddress: { [unowned self] in address },
                                 carrierIPv6Only: { [unowned self] in ipv6Only }, idleStopAfter: { [unowned self] in idleAfter },
                                 lowBatteryStop: { [unowned self] in batteryLevel }, battery: { [unowned self] _ in battery },
                                 dns: { [unowned self] in
                                     let run = onDNS
                                     onDNS = nil
                                     run?()
                                     return dns
                                 }, blockLocal: { [unowned self] in blockLocal },
                                 now: { [unowned self] in now }, hostName: names, hadIPv6: { true }, knocker: knocker,
                                 internetVPN: { [unowned self] in Interfaces.Reading(vpn: vpn) }, internetLeaves: { [unowned self] in leavesFrom == $0 },
                                 onlyThroughVPN: { [unowned self] in onlyThroughVPN },
                                 wifiNetworks: { [unowned self] in networks }, clock: { [unowned self] in instant })
    }

    /// Over Wi-Fi nobody uses Tether until a device connects, and there's no proxy to count.
    func testOverWiFiWhoUsesTetherSaysSo() {
        makeSession()
        XCTAssertTrue(session.setProxy(on: true))
        join()
        XCTAssertTrue(session.approveWiFi(session.wifiOffer!))
        server.proxyOpen = 1
        session.sampleTraffic()
        XCTAssertFalse(session.proxyInUse)
        XCTAssertEqual(session.usingTether, UsingTether(wiFi: true), "the proxy that isn't there isn't added either")
    }

    /// Time passes on both clocks, with no watcher round in it.
    private func pass(_ seconds: Int) {
        now += TimeInterval(seconds)
        instant += .seconds(seconds)
    }

    /// The iPhone joins the Wi-Fi network.
    private func join(_ network: WiFiNetwork? = nil, _ path: WiFiPath? = nil) {
        networks = [network ?? self.network]
        session.wifiPathChanged(path ?? self.path)
    }

    private func leave() {
        networks = []
        session.wifiPathChanged(nil)
    }

    /// Joined, asked and confirmed.
    @discardableResult
    private func share(file: StaticString = #filePath, line: UInt = #line) throws -> WiFiOffer {
        join()
        let offer = try XCTUnwrap(session.wifiOffer, file: file, line: line)
        XCTAssertTrue(session.approveWiFi(offer), file: file, line: line)
        return offer
    }

    private func assertEnded(_ why: WiFiEnd?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(session.mode, .off, file: file, line: line)
        XCTAssertFalse(session.running, file: file, line: line)
        XCTAssertFalse(server.running, file: file, line: line)
        XCTAssertEqual(session.wifiEnded, why, file: file, line: line)
    }

    private var endpoint: String? {
        session.wireGuardReady.flatMap { session.wireGuardConfig(for: $0) }?
            .split(separator: "\n").first { $0.hasPrefix("Endpoint") }.map(String.init)
    }

    /// These devices connect from `client`, and the sampler reads it.
    private func connect(_ peers: [WireGuardSetup.Peer], from client: String) {
        server.connected = Set(peers.map(\.address))
        server.endpoints = Dictionary(uniqueKeysWithValues: peers.map { ($0.address, client) })
        session.sampleTraffic()
    }

    private func request(_ path: String) -> ConfigPage.Request {
        ConfigPage.Request(Data("GET \(path) HTTP/1.1\r\nHost: 192.168.8.2\r\n\r\n".utf8), hosts: ["192.168.8.2"])
    }

    /// A sheet giving a guest a new config gets no code for a new device when the mode changes (#525).
    func testAModeChangeEndsTheCodeForAGuestsNewConfig() throws {
        var setup = WireGuardSetup.new()
        let ipad = try XCTUnwrap(setup.addPeer(name: "iPad"))
        address = hotspot
        makeSession(saved: setup)
        session.syncWithHotspot()
        XCTAssertTrue(session.keepWireGuardDevice(ipad.id, for: .hour))
        session.openAddWindow(replacing: ipad.id)
        address = nil
        session.syncWithHotspot()
        try share()
        XCTAssertFalse(session.addWindowOpen)
        XCTAssertNil(server.lastSetup?.ready)
        session.closeAddWindow()
        XCTAssertFalse(session.addWindowOpen)
    }

    /// What goes over Wi-Fi counts for the total limit too, and stops at it (#512).
    func testTheTotalLimitCountsAndBlocksOnWiFiToo() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        makeSession(saved: setup)
        try share()
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [nil])
        server.totals = TrafficTotals(bytesUp: 0, bytesDown: 1_000)
        session.sampleTraffic()
        XCTAssertTrue(session.totalBlocked)
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [.byYou])
    }

    // MARK: Offer and approval

    /// iOS can suspend Tether between the check and the start: the permission counts from the check,
    /// so it doesn't start over on whatever network the iPhone woke on.
    func testThePermissionCountsFromTheCheckNotFromTheStart() throws {
        makeSession()
        join()
        let offer = try XCTUnwrap(session.wifiOffer)
        let checked = instant
        onDNS = { [unowned self] in pass(30) } // read for the start, after the check
        XCTAssertTrue(session.approveWiFi(offer))
        XCTAssertEqual(server.lastWiFi?.deadline, checked + HotspotSession.wifiGap)
    }

    func testJoiningAWiFiNetworkOffersItAndSharesNothing() {
        makeSession()
        XCTAssertNil(session.wifiOffer)
        join()
        session.watch()
        session.wake(byYou: true)
        XCTAssertEqual(session.wifiOffer?.network, network)
        XCTAssertEqual(session.mode, .off)
        XCTAssertEqual(server.starts, [])
    }

    func testNoOfferWithoutAUsableNetworkOrWithTheHotspotOn() {
        makeSession()
        session.wifiPathChanged(path) // no address yet
        XCTAssertNil(session.wifiOffer)
        networks = [WiFiNetwork(name: "en0", index: 14, address: "169.254.1.2", prefixLength: 16)]
        session.watch()
        XCTAssertNil(session.wifiOffer)
        networks = [network] // the address arrives, with no word from the monitor
        session.watch()
        XCTAssertEqual(session.wifiOffer?.network, network)
        address = hotspot
        session.watch()
        XCTAssertNil(session.wifiOffer)
    }

    func testApprovingSharesOnTheNetworksAddressByAPermission() throws {
        makeSession()
        try share()
        XCTAssertEqual(session.mode, .wifi(network))
        XCTAssertTrue(session.sharing)
        XCTAssertNil(session.wifiOffer)
        XCTAssertEqual(server.starts, ["192.168.8.2"])
        // The server's own way out too, the iPhone's route with the cellular switch off (#507).
        XCTAssertEqual(server.lastWiFi, WiFiPermission(network: network, deadline: instant + HotspotSession.wifiGap,
                                                       egress: EgressDecision(run: 1, generation: 1, route: .off, deadline: nil)))
        XCTAssertTrue(sound.playing)
        XCTAssertEqual(endpoint, "Endpoint = 192.168.8.2:51820")
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(session.androidConfig(for: ready).contains("Endpoint = 192.168.8.2:51820"))
    }

    func testEachRoundRenewsThePermission() throws {
        makeSession()
        try share()
        let before = server.renewals
        pass(15)
        session.watch()
        XCTAssertGreaterThan(server.renewals, before)
    }

    func testAConfirmationMadeForSomethingElseNowIsRefused() throws {
        makeSession()
        func refused(_ change: () -> Void, _ why: String) throws {
            address = nil
            leave()
            join()
            let offer = try XCTUnwrap(session.wifiOffer, why)
            change()
            XCTAssertFalse(session.approveWiFi(offer), why)
            XCTAssertEqual(server.starts, [], why)
        }
        try refused({ leave() }, "the network went")
        try refused({ leave(); join() }, "it went and came back")
        try refused({ join(nil, WiFiPath(name: "en0", index: 14, gateways: ["192.168.8.254"])) }, "another network")
        try refused({ networks = [WiFiNetwork(name: "en0", index: 14, address: "192.168.8.3", prefixLength: 24)] }, "another address")
        try refused({ networks = [WiFiNetwork(name: "en0", index: 14, address: "192.168.8.2", prefixLength: 16)] }, "another mask")
        try refused({ pass(60) }, "a long time unwatched")
        try refused({ address = hotspot }, "the hotspot came on")
    }

    // MARK: How an approval ends

    func testLosingTheNetworkEndsTheApprovalForGood() throws {
        makeSession()
        try share()
        leave()
        assertEnded(.networkChanged)
        join() // the same one again
        session.watch()
        session.wake(byYou: true)
        assertEnded(.networkChanged)
        XCTAssertEqual(session.wifiOffer?.network, network)
        XCTAssertEqual(server.starts.count, 1)
    }

    func testAnyChangeOfTheNetworkEndsTheApproval() throws {
        let moved = WiFiNetwork(name: "en0", index: 14, address: "192.168.8.3", prefixLength: 24)
        var twin = network, movedTwin = moved
        (twin.linkLocal, movedTwin.linkLocal) = (["fe80::2%en0"], ["fe80::2%en0"])
        let changes: [(String, WiFiEnd, () -> Void)] = [
            ("gateway", .networkChanged, { [unowned self] in join(nil, WiFiPath(name: "en0", index: 14, gateways: ["192.168.8.254"])) }),
            ("another network", .networkChanged, { [unowned self] in join(moved, WiFiPath(name: "en0", index: 14, gateways: ["192.168.8.254"])) }),
            ("address", .addressChanged, { [unowned self] in networks = [moved]; session.watch() }),
            ("mask", .networkChanged, { [unowned self] in networks = [WiFiNetwork(name: "en0", index: 14, address: "192.168.8.2", prefixLength: 16)]; session.watch() }),
            ("no address", .networkChanged, { [unowned self] in networks = []; session.watch() }),
            ("link-local address", .networkChanged, { [unowned self] in networks = [twin]; session.watch() }),
            ("both addresses", .networkChanged, { [unowned self] in networks = [movedTwin]; session.watch() }),
        ]
        for (what, why, change) in changes {
            makeSession()
            try share()
            change()
            XCTAssertEqual(session.wifiEnded, why, what)
            XCTAssertFalse(server.running, what)
            XCTAssertEqual(server.starts.count, 1, what)
            leave()
        }
    }

    /// Once the hotspot shares, what ended the Wi-Fi sharing before it is old news: no card for it
    /// when the hotspot goes again.
    func testSharingOnTheHotspotForgetsHowWiFiSharingEnded() throws {
        makeSession()
        try share()
        leave()
        address = hotspot
        session.watch()
        XCTAssertEqual(session.mode, .hotspot)
        XCTAssertNil(session.wifiEnded)
        address = nil
        session.watch()
        assertEnded(nil)
    }

    /// The note says to turn off Personal Hotspot, which isn't the way to stop on Wi-Fi.
    func testSharingOnWiFiDropsTheNoteAboutAStopThatDidNothing() throws {
        makeSession()
        session.ignoreStop()
        try share()
        XCTAssertFalse(session.stopIgnored)
    }

    func testTheSameReportAgainKeepsTheApproval() throws {
        makeSession()
        try share()
        session.wifiPathChanged(path)
        XCTAssertTrue(session.sharing)
    }

    /// Two routers can hand out the same addresses, and iOS can switch between their networks with
    /// no report of a loss. It makes another link-local address for each network.
    func testTheSameReportForAnotherNetworkEndsSharingAtOnce() throws {
        makeSession()
        try share()
        var twin = network
        twin.linkLocal = ["fe80::2%en0"]
        join(twin)
        assertEnded(.networkChanged)
        XCTAssertEqual(session.wifiOffer?.network, twin)
    }

    func testAShortGapInTheWatcherKeepsTheApproval() throws {
        makeSession(sceneActive: false)
        try share()
        pass(36) // two background rounds, late
        session.watch()
        XCTAssertTrue(session.sharing)
    }

    /// The same address after a suspension says nothing: it can be another network. Whatever comes
    /// first after it ends the approval, before the server is told anything.
    func testALongGapEndsTheApprovalBeforeAnythingTouchesTheServer() throws {
        let firsts: [(String, (HotspotSession) -> Void)] = [
            ("round", { $0.watch() }),
            ("sample", { $0.sampleTraffic() }),
            ("network change", { $0.checkVPN() }),
            ("opened", { $0.cameOnScreen() }),
            ("Add a device", { $0.openAddWindow() }),
            ("DNS", { $0.dnsChanged() }),
        ]
        for (what, first) in firsts {
            vpn = "utun4"
            onlyThroughVPN = true
            makeSession()
            try share()
            vpn = nil // checkVPN has something to reconfigure
            let setups = server.setups.count
            pass(41)
            first(session)
            XCTAssertEqual(session.wifiEnded, .interrupted, what)
            XCTAssertFalse(server.running, what)
            XCTAssertEqual(server.starts.count, 1, what)
            XCTAssertEqual(server.setups.count, setups, what)
            leave()
        }
    }

    func testAPermissionThatRanOutEndsTheApproval() throws {
        makeSession()
        try share()
        server.renewError = FakeServer.Failure()
        session.watch()
        assertEnded(.interrupted)
    }

    func testAStartThatFailedIsTriedAgainWithAPermission() throws {
        makeSession()
        join()
        server.startError = FakeServer.Failure()
        XCTAssertTrue(session.approveWiFi(try XCTUnwrap(session.wifiOffer)))
        XCTAssertEqual(session.mode, .wifi(network))
        XCTAssertFalse(session.sharing)
        XCTAssertNotNil(session.wireGuardProblem)
        server.startError = nil
        pass(15)
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertEqual(server.starts, ["192.168.8.2", "192.168.8.2"])
        XCTAssertNotNil(server.lastWiFi)
        XCTAssertEqual(page.starts, [])
    }

    func testTheHotspotAppearingStopsAndStartsOnIt() throws {
        makeSession()
        try share()
        address = hotspot
        session.watch()
        XCTAssertEqual(session.mode, .hotspot)
        XCTAssertEqual(session.wifiEnded, .hotspot)
        XCTAssertEqual(server.stops, 1)
        XCTAssertEqual(server.starts, ["192.168.8.2", hotspot])
        XCTAssertNil(server.lastWiFi)
        XCTAssertEqual(server.listens, [])
        XCTAssertEqual(page.starts, ["\(hotspot):80"])
        XCTAssertEqual(endpoint, "Endpoint = 172.20.10.1:51820")
    }

    /// Also when the hotspot's first start fails, and when it comes on IPv6: never `listenToo`.
    func testTheIPv6HotspotAppearingStopsAndStartsOnItThroughAFailedStart() throws {
        ipv6Only = true
        makeSession()
        try share()
        address = carrier6
        server.startError = FakeServer.Failure()
        session.watch()
        XCTAssertEqual(session.mode, .hotspot)
        XCTAssertFalse(session.sharing)
        XCTAssertEqual(page.starts, [])
        server.startError = nil
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertEqual(server.starts, ["192.168.8.2", "\(hotspot),\(carrier6)", "\(hotspot),\(carrier6)"])
        XCTAssertNil(server.lastWiFi)
        XCTAssertEqual(server.listens, [])
    }

    /// A Wi-Fi network can give the iPhone the hotspot's own address: still a full stop and start.
    func testAModeChangeWithTheSameAddressStartsAnew() throws {
        makeSession()
        address = hotspot
        session.watch()
        XCTAssertEqual(session.mode, .hotspot)
        address = nil // gone, before a round says so
        join(WiFiNetwork(name: "en0", index: 14, address: hotspot, prefixLength: 28))
        XCTAssertTrue(session.approveWiFi(try XCTUnwrap(session.wifiOffer)))
        XCTAssertEqual(server.stops, 1)
        XCTAssertEqual(server.starts, [hotspot, hotspot])
        XCTAssertNotNil(server.lastWiFi)
        XCTAssertFalse(page.running)
    }

    func testTheStopButtonEndsTheApproval() throws {
        makeSession()
        try share()
        session.stopWiFi()
        assertEnded(nil)
        XCTAssertNil(session.idleStopped, "the hotspot still starts by itself")
        session.watch()
        XCTAssertEqual(server.starts.count, 1)
        XCTAssertEqual(session.wifiOffer?.network, network)
    }

    /// A widget, Control Center or Shortcuts with Tether on screen. On the hotspot nothing there stops
    /// it but the hotspot, and here there's nothing to turn off: it ends as Stop in Tether does, so the
    /// hotspot still starts by itself.
    func testAStopFromOutsideOnScreenEndsAsStopInTetherDoes() throws {
        makeSession()
        var events: [StatsEvent] = []
        session.onStats = { event, _ in events.append(event) }
        try share()
        XCTAssertTrue(session.stopNow())
        assertEnded(nil)
        XCTAssertNil(session.idleStopped)
        XCTAssertFalse(session.stopIgnored)
        XCTAssertTrue(events.contains(.stopped(.byYou)))
        session.watch()
        XCTAssertEqual(server.starts.count, 1, "starting again doesn't approve")
        XCTAssertEqual(session.wifiOffer?.network, network)
        address = hotspot // a device joins the hotspot, with Tether still in front
        session.watch()
        XCTAssertEqual(session.mode, .hotspot)
        XCTAssertEqual(server.starts.count, 2)
    }

    /// From the background it stays stopped, and the approval is gone: opening Tether doesn't bring
    /// Wi-Fi sharing back.
    func testAStopFromOutsideInTheBackgroundNeverLetsWiFiSharingResume() throws {
        makeSession()
        try share()
        session.leftScreen()
        XCTAssertTrue(session.stopNow())
        XCTAssertEqual(session.idleStopped?.byYou, true)
        XCTAssertFalse(sound.playing)
        assertEnded(nil)
        join()
        session.watch()
        session.cameOnScreen()
        join()
        session.watch()
        session.wake(byYou: true)
        XCTAssertNil(session.idleStopped)
        XCTAssertEqual(server.starts.count, 1)
        assertEnded(nil)
        XCTAssertEqual(session.wifiOffer?.network, network)
    }

    /// Stop Tether answers that it stopped, on screen too, where no stopped state says so.
    func testStopTetherSaysWiFiSharingStopped() throws {
        makeSession()
        try share()
        let onScreen = session.shortcutStop { session.stopNow() }
        XCTAssertTrue(onScreen.stopped)
        XCTAssertEqual(ShortcutReply.stop(onScreen), "Wi-Fi sharing stopped")
        try share()
        session.leftScreen()
        let away = session.shortcutStop { session.stopNow() }
        XCTAssertTrue(away.stopped)
        XCTAssertEqual(ShortcutReply.stop(away), "Tether is stopped. Open it, or run Start Tether, to share again.")
    }

    func testStopTetherWithTetherOpenOnTheHotspotStillSaysItDidNothing() {
        makeSession()
        address = hotspot
        session.watch()
        let state = session.shortcutStop { session.stopNow() }
        XCTAssertFalse(state.stopped)
        XCTAssertEqual(ShortcutReply.stop(state), Copy.stopIgnored)
    }

    func testTheIdleStopEndsTheApprovalAndASavedProxyDoesNotHoldItOff() throws {
        idleAfter = .tenMinutes
        var saved = WireGuardSetup.new()
        saved.proxy = WireGuardSetup.Proxy(on: true, paused: .until(now + 3600))
        makeSession(sceneActive: false, saved: saved)
        try share()
        session.watch()
        for _ in 0..<40 where session.idleStopped == nil {
            pass(15)
            session.watch()
        }
        XCTAssertNotNil(session.idleStopped)
        XCTAssertEqual(session.mode, .off)
        XCTAssertNil(session.wifiEnded)
        session.cameOnScreen()
        XCTAssertEqual(server.starts.count, 1)
    }

    func testALowBatteryStopEndsTheApproval() throws {
        batteryLevel = .twenty
        makeSession(sceneActive: false)
        try share()
        battery = LowBatteryStop.Battery(percent: 10, charging: false)
        session.watch()
        XCTAssertEqual(session.idleStopped?.lowBattery, .twenty)
        XCTAssertEqual(session.mode, .off)
        battery.charging = true
        session.cameOnScreen()
        XCTAssertEqual(server.starts.count, 1)
    }

    func testARelaunchHasNoApproval() throws {
        makeSession()
        try share()
        let saved = try XCTUnwrap(session.backupSetup)
        makeSession(saved: saved)
        join()
        session.wake(byYou: true)
        XCTAssertEqual(session.mode, .off)
        XCTAssertEqual(server.starts, [])
    }

    // MARK: What the mode leaves out

    func testThereIsNoPageAndItAnswersNothing() throws {
        makeSession()
        try share()
        session.openAddWindow()
        for _ in 0..<3 { session.watch() }
        XCTAssertEqual(page.starts, [])
        XCTAssertEqual(session.pageHosts, [])
        XCTAssertEqual(session.pageReadyHosts, [])
        for path in ["/", ConfigPage.configPath, "/proxy.pac"] {
            XCTAssertEqual(session.pageResponse(request(path), from: "192.168.8.7"), ConfigPage.notFound, path)
        }
        XCTAssertEqual(session.wireGuardPeers.count, 0, "nothing was downloaded")
    }

    func testASavedProxyNeverReachesTheServer() throws {
        var saved = WireGuardSetup.new()
        saved.proxy = WireGuardSetup.Proxy(on: true)
        _ = saved.addPeer(name: "Mac")
        makeSession(saved: saved)
        try share()
        let peer = try XCTUnwrap(session.wireGuardPeers.first)
        session.pauseWireGuardDevice(peer.id)
        session.resumeWireGuardDevice(peer.id)
        session.setProxy(on: false)
        session.setProxy(on: true)
        session.dnsChanged()
        session.openAddWindow()
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup)))
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertGreaterThan(server.setups.count, 5)
        XCTAssertTrue(server.setups.allSatisfy { $0.proxy == nil })
        XCTAssertNotNil(server.lastWiFi, "restored, it starts with the permission")
        XCTAssertEqual(session.proxy?.on, true, "saved as it was")
        address = hotspot
        session.watch()
        XCTAssertEqual(server.lastSetup?.proxy?.on, true)
    }

    func testLocalNetworksAreBlockedWhateverTheSettingSays() throws {
        blockLocal = false
        makeSession()
        try share()
        XCTAssertEqual(server.lastBlockLocal, true)
        session.watch() // the first round after a start sends the list once
        let setups = server.setups.count
        session.watch()
        session.watch()
        XCTAssertEqual(server.setups.count, setups, "and not sent again each round")
        address = hotspot
        session.watch()
        XCTAssertEqual(server.lastBlockLocal, false)
    }

    func testADNSServerOnTheNetworkIsReplacedByTheDefault() throws {
        for choice in [DNSChoice.Upstream.servers(["192.168.8.1", "1.1.1.1"]), .servers(["9.9.9.9", "192.168.8.1"]),
                       .doh(URL(string: "https://192.168.8.1/dns-query")!)] {
            dns = choice
            makeSession()
            join()
            XCTAssertTrue(session.wifiSkipsDNS, "the confirmation can say so: \(choice)")
            XCTAssertTrue(session.approveWiFi(try XCTUnwrap(session.wifiOffer)))
            XCTAssertTrue(session.wifiSkipsDNS)
            XCTAssertEqual(server.lastDNS, DNSChoice.defaultUpstream, "\(choice)")
            session.dnsChanged()
            XCTAssertEqual(server.lastDNS, DNSChoice.defaultUpstream, "\(choice)")
            address = hotspot
            session.watch()
            XCTAssertEqual(server.lastDNS, choice, "the hotspot takes it")
            XCTAssertFalse(session.wifiSkipsDNS)
            address = nil
            session.watch()
            leave()
        }
        dns = .servers(["9.9.9.9"])
        makeSession()
        try share()
        XCTAssertEqual(server.lastDNS, dns)
        XCTAssertFalse(session.wifiSkipsDNS)
    }

    func testNoNeighborsAreKnocked() async throws {
        makeSession()
        try share()
        await session.knockNeighbors()
        XCTAssertEqual(knocker.rounds.count, 0)
        session.neighborsAnswered([HotspotKnock(address: "172.20.10.3", answer: .open)])
        XCTAssertEqual(session.notUsingTether, [])
    }

    func testAKnockUnderWayIsCancelledAndItsAnswersDropped() async throws {
        makeSession()
        address = hotspot
        session.watch()
        knocker.answers = [HotspotKnock(address: "172.20.10.3", answer: .open)]
        var cancelled = false
        knocker.meanwhile = { [unowned self] in
            address = nil
            join()
            XCTAssertTrue(session.approveWiFi(session.wifiOffer!))
            cancelled = Task.isCancelled
        }
        await session.knockNeighbors()
        XCTAssertTrue(cancelled)
        XCTAssertEqual(session.notUsingTether, [])
    }

    func testTheCarrierIsNeitherMeasuredNorPinged() throws {
        makeSession()
        try share()
        session.sampleTraffic()
        session.measureCarrier()
        XCTAssertEqual(server.carrierCalls, [])
    }

    // MARK: What the screens say

    func testTheStatusCardSaysItsOverWiFi() {
        XCTAssertEqual(UsingTether.headline(devices: 1, proxy: false, paused: 0, added: true, wiFi: true), "Over Wi-Fi · 1 device connected")
        XCTAssertEqual(UsingTether.headline(devices: 2, proxy: false, paused: 0, added: true, wiFi: true), "Over Wi-Fi · 2 devices connected")
        XCTAssertEqual(UsingTether.headline(devices: 0, proxy: false, paused: 0, added: true, wiFi: true), "Over Wi-Fi · No device connected")
    }

    /// Tether can't see a device join a Wi-Fi network, so that step ticks with the rest.
    func testJoiningTheWiFiIsNotTickedUntilTheDeviceConnects() {
        let device = WireGuardSetup.Peer(name: "Device", publicKey: Data(), address: "10.7.0.2")
        let before = AddDeviceProgress(ready: device.id, peers: [], connected: [], hotspotOn: true, wiFi: true)
        XCTAssertEqual(before.steps, [.toDo, .toDo, .toDo, .toDo])
        XCTAssertEqual(before.current, 1)
        let after = AddDeviceProgress(ready: device.id, peers: [device], connected: [device.address], hotspotOn: true, wiFi: true)
        XCTAssertEqual(after.steps, [.done, .done, .done, .done])
    }

    func testALinkMeasuredOverWiFiSaysSo() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let at = calendar.date(from: DateComponents(year: 2026, month: 10, day: 17, hour: 18, minute: 1))!
        let link = LinkQuality(sent: 20, got: 20, ping: 4, jitter: 1, at: at)
        XCTAssertEqual(link.footer(name: "iPad", calendar: calendar, locale: Locale(identifier: "en_US"), wiFi: true)?
            .replacingOccurrences(of: "\u{202F}", with: " "), "20 pings over Wi-Fi at 6:01 PM.")
        XCTAssertEqual(LinkQuality(measuring: true).footer(name: "iPad", wiFi: true), "Measuring with 20 pings over Wi-Fi.")
    }

    // MARK: Devices and Add a device

    func testACodeShownForOneModeDoesNotWorkInTheNext() throws {
        makeSession()
        address = hotspot
        session.watch()
        session.openAddWindow()
        let onHotspot = try XCTUnwrap(session.wireGuardReady)
        address = nil
        session.watch()
        try share()
        let onWiFi = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNotEqual(onWiFi.publicKey, onHotspot.publicKey)
        XCTAssertEqual(server.lastSetup?.ready?.publicKey, onWiFi.publicKey, "the open sheet's new code works")
        leave()
        XCTAssertNotEqual(session.wireGuardReady?.publicKey, onWiFi.publicKey)
        XCTAssertTrue(session.addWindowOpen)
    }

    func testAClosedWindowAndAReplacementDoNotOutliveAModeChange() throws {
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "Mac")
        makeSession(saved: saved)
        address = hotspot
        session.watch()
        session.openAddWindow(replacing: session.wireGuardPeers[0].id)
        XCTAssertNotNil(session.replacing)
        address = nil
        session.watch()
        try share()
        XCTAssertNil(session.replacing)
        session.closeAddWindow()
        XCTAssertTrue(session.addWindowOpen, "10 minutes from closing")
        session.stopWiFi()
        XCTAssertFalse(session.addWindowOpen)
        try share()
        XCTAssertNil(server.lastSetup?.ready)
    }

    func testANewDeviceIsSavedOnTheWiFiAddressEvenOnAnIPv6OnlyCarrier() throws {
        ipv6Only = true
        names = FakeHostName()
        makeSession()
        try share()
        session.openAddWindow()
        let name = HostName.name(for: devices.setup.serverPublicKey)
        XCTAssertEqual(endpoint, "Endpoint = \(name):51820")
        XCTAssertEqual(session.deviceHost, name)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        server.endpoints[ready.address] = "192.168.8.7:5000"
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [name])
    }

    /// A joined Wi-Fi can give the iPhone the hotspot's own address. It's still not where the device
    /// was on the hotspot.
    func testAWiFiAddressEqualToTheHotspotsKeepsWhatToPutBack() throws {
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "iPad", host: "2001:db8::1")
        makeSession(saved: saved)
        join(WiFiNetwork(name: "en0", index: 14, address: hotspot, prefixLength: 24))
        XCTAssertTrue(session.approveWiFi(try XCTUnwrap(session.wifiOffer)))
        connect(session.wireGuardPeers, from: "172.20.10.7:5000")
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot])
        XCTAssertEqual(session.wireGuardPeers.map { session.hotspotEndpoint(of: $0) }, ["[2001:db8::1]:51820"])
    }

    // MARK: The iPhone's name, so one Endpoint does for both

    /// The name is answered on the Wi-Fi network's own interface while it's shared, and taken down
    /// when that ends.
    func testTheNameIsAnsweredOnTheWiFiNetworkWhileSharingThere() throws {
        names = FakeHostName()
        makeSession()
        try share()
        let name = HostName.name(for: devices.setup.serverPublicKey)
        XCTAssertEqual(names?.published, HostNameRecord(name: name, address: network.address, interface: network.index))
        session.stopWiFi()
        XCTAssertNil(names?.published)
    }

    func testAnEndedApprovalTakesTheNameDown() throws {
        names = FakeHostName()
        makeSession()
        try share()
        leave()
        XCTAssertNil(names?.published)
    }

    /// Once mDNS has confirmed it, a config made over Wi-Fi names the iPhone and carries the address
    /// for a device that can't look it up, and the device that connects is saved on the name.
    func testAConfigMadeOverWiFiNamesTheIPhone() throws {
        names = FakeHostName()
        makeSession()
        try share()
        session.openAddWindow()
        let name = HostName.name(for: devices.setup.serverPublicKey)
        XCTAssertEqual(session.deviceHost, name)
        XCTAssertEqual(endpoint, "Endpoint = \(name):51820")
        let ready = try XCTUnwrap(session.wireGuardReady)
        let config = try XCTUnwrap(session.wireGuardConfig(for: ready))
        XCTAssertTrue(config.contains("Endpoint = 192.168.8.2:51820"), "the comment for a device without .local")
        server.connected = [ready.address]
        server.endpoints[ready.address] = "192.168.8.7:5000"
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [name])
        XCTAssertNil(session.newConfig(session.wireGuardPeers[0]))
    }

    /// Android's code has the address, and after it was shown a connection can't be told from the
    /// other code's, so the device is saved on the address it reached.
    func testAnAndroidCodeNeverSavesTheName() throws {
        names = FakeHostName()
        makeSession()
        try share()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        _ = session.wireGuardConfig(for: ready) // the sheet opens on the iPhone's code
        XCTAssertTrue(session.androidConfig(for: ready).contains("Endpoint = 192.168.8.2:51820"))
        server.connected = [ready.address]
        server.endpoints[ready.address] = "192.168.8.7:5000"
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), ["192.168.8.2"])
    }

    /// Also a new code shown first as Android's: the sheet can stay there.
    func testAnAndroidCodeShownFirstNeverSavesTheName() throws {
        names = FakeHostName()
        makeSession()
        try share()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        _ = session.androidConfig(for: ready)
        _ = session.wireGuardConfig(for: ready) // switched to iPhone, iPad
        connect([ready.peer], from: "192.168.8.7:5000")
        XCTAssertEqual(session.wireGuardPeers.map(\.host), ["192.168.8.2"])
    }

    /// Still being checked, or taken: the config has the address, which works.
    func testAConfigHasTheAddressWhileTheNameIsNotAnswered() throws {
        names = FakeHostName()
        names?.confirms = false
        makeSession()
        try share()
        session.openAddWindow()
        XCTAssertEqual(endpoint, "Endpoint = 192.168.8.2:51820")
        names?.confirms = true
        names?.refuses = "taken by another device on the network"
        XCTAssertEqual(endpoint, "Endpoint = 192.168.8.2:51820")
    }

    /// The same name is answered on a hotspot that gives devices IPv4, so a config made over Wi-Fi,
    /// or one changed by hand to the name, connects there too.
    func testTheNameIsAnsweredOnAnIPv4HotspotToo() throws {
        names = FakeHostName()
        var saved = WireGuardSetup.new()
        let name = HostName.name(for: saved.serverPublicKey)
        _ = saved.addPeer(name: "iPad", host: name)
        makeSession(saved: saved)
        address = hotspot
        session.watch()
        XCTAssertEqual(names?.published?.address, hotspot)
        connect(session.wireGuardPeers, from: "172.20.10.3:5000")
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [name], "the address it reached doesn't replace the name")
        XCTAssertNil(session.newConfig(session.wireGuardPeers[0]))
    }

    /// Never on a carrier that gives the iPhone IPv6 only, also before its IPv6 address is there: an
    /// iPhone, iPad or Mac would take the IPv4 address and have no way to reach it.
    func testNoIPv4AnswerOnAnIPv6OnlyCarrier() {
        names = FakeHostName()
        ipv6Only = true
        makeSession()
        address = hotspot
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertNil(names?.published)
    }

    /// The name is still what the hotspot needs, so a connection over Wi-Fi doesn't replace it.
    func testADeviceOnTheNameKeepsItAfterConnectingOverWiFi() throws {
        names = FakeHostName()
        var saved = WireGuardSetup.new()
        let name = HostName.name(for: saved.serverPublicKey)
        _ = saved.addPeer(name: "Mac", host: hotspot)
        _ = saved.addPeer(name: "iPad", host: name)
        _ = saved.addPeer(name: "Pixel")
        makeSession(saved: saved)
        try share()
        let peers = session.wireGuardPeers
        server.connected = Set(peers.map(\.address))
        server.endpoints = Dictionary(uniqueKeysWithValues: peers.map { ($0.address, "192.168.8.7:5000") })
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), ["192.168.8.2", name, "192.168.8.2"])
        XCTAssertEqual(session.wireGuardPeers.map { session.hotspotEndpoint(of: $0) },
                       ["172.20.10.1:51820", "\(name):51820", "172.20.10.1:51820"])
    }

    /// Connecting over Wi-Fi saves the Wi-Fi address as where the config points. What it had for the
    /// hotspot is still what to put back: an Android phone on an IPv6-only carrier can't resolve the
    /// name a new config would have there.
    func testADevicesHotspotHostSurvivesConnectingOverWiFi() throws {
        ipv6Only = true
        names = FakeHostName()
        var saved = WireGuardSetup.new()
        let name = HostName.name(for: saved.serverPublicKey)
        _ = saved.addPeer(name: "PC", host: hotspot)
        _ = saved.addPeer(name: "Pixel", host: "2001:db8::1")
        _ = saved.addPeer(name: "Added", host: "192.168.8.2") // over Wi-Fi
        makeSession(saved: saved)
        try share()
        let before = ["172.20.10.1:51820", "[2001:db8::1]:51820", "\(name):51820"]
        func endpoints(_ peers: [WireGuardSetup.Peer]? = nil) -> [String] {
            (peers ?? session.wireGuardPeers).map { session.hotspotEndpoint(of: $0) }
        }
        XCTAssertEqual(endpoints(), before)
        connect(session.wireGuardPeers, from: "192.168.8.7:5000")
        XCTAssertEqual(session.wireGuardPeers.map(\.host), ["192.168.8.2", "192.168.8.2", "192.168.8.2"])
        XCTAssertEqual(endpoints(), before)
        connect(session.wireGuardPeers, from: "192.168.8.7:5000")
        XCTAssertEqual(endpoints(), before, "the next read keeps it too")

        let setup = try XCTUnwrap(session.backupSetup)
        XCTAssertEqual(endpoints(try TetherBackup(setup: setup, settings: nil, made: now, app: "1").setup().peers), before)
        makeSession(saved: setup) // Tether opened again
        XCTAssertEqual(endpoints(), before)

        // On the hotspot their configs still point at the Wi-Fi, until they're put back.
        address = hotspot
        session.watch()
        XCTAssertEqual(session.mode, .hotspot)
        XCTAssertEqual(session.wireGuardPeers.map { session.newConfig($0) }, [.oldAddress, .oldAddress, .oldAddress])
        XCTAssertEqual(endpoints(), before)
        connect([session.wireGuardPeers[0]], from: "172.20.10.2:5000")
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot, "192.168.8.2", "192.168.8.2"])
        XCTAssertEqual(endpoints(), before)
    }

    /// Where it connected on the hotspot last is what goes back, not an address from before that.
    func testALaterHotspotConnectionIsWhatGoesBack() throws {
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "PC", host: "2001:db8::1")
        makeSession(saved: saved)
        try share()
        connect(session.wireGuardPeers, from: "192.168.8.7:5000")
        leave()
        address = hotspot
        session.watch()
        connect(session.wireGuardPeers, from: "172.20.10.2:5000")
        XCTAssertEqual(session.wireGuardPeers.map { session.hotspotEndpoint(of: $0) }, ["172.20.10.1:51820"])
        address = nil
        session.watch()
        try share()
        connect(session.wireGuardPeers, from: "192.168.8.7:5000")
        XCTAssertEqual(session.wireGuardPeers.map(\.host), ["192.168.8.2"])
        XCTAssertEqual(session.wireGuardPeers.map { session.hotspotEndpoint(of: $0) }, ["172.20.10.1:51820"])
    }

    /// A restore keeps where a device's config points as known here, what it had for the hotspot
    /// with it, over the backup's.
    func testARestoreKeepsTheHotspotHostKnownHere() throws {
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "PC", host: "2001:db8::1")
        makeSession(saved: saved)
        try share()
        connect(session.wireGuardPeers, from: "192.168.8.7:5000")
        var backup = try XCTUnwrap(session.backupSetup)
        backup.peers[0].host = "2001:db8::2"
        backup.peers[0].hotspotHost = nil
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertEqual(session.wireGuardPeers.map(\.host), ["192.168.8.2"])
        XCTAssertEqual(session.wireGuardPeers.map { session.hotspotEndpoint(of: $0) }, ["[2001:db8::1]:51820"])
        // And what's known here as a hotspot address takes nothing from the backup.
        leave()
        address = hotspot
        session.watch()
        connect(session.wireGuardPeers, from: "172.20.10.2:5000")
        backup.peers[0].host = "192.168.8.2"
        backup.peers[0].hotspotHost = "2001:db8::2"
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot])
        XCTAssertEqual(session.wireGuardPeers.map(\.hotspotHost), [nil])
    }

    /// A new config given over Wi-Fi takes the device's place in the list, what it used on the hotspot
    /// with it.
    func testANewConfigOverWiFiKeepsTheHotspotHost() throws {
        ipv6Only = true
        names = FakeHostName()
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "Pixel", host: "2001:db8::1")
        makeSession(saved: saved)
        try share()
        session.openAddWindow(replacing: session.wireGuardPeers[0].id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        server.endpoints[ready.address] = "192.168.8.7:5000"
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.publicKey), [ready.publicKey])
        XCTAssertEqual(session.wireGuardPeers.map(\.host), ["192.168.8.2"])
        XCTAssertEqual(session.wireGuardPeers.map { session.hotspotEndpoint(of: $0) }, ["[2001:db8::1]:51820"])
    }

    /// 172.20.10.1 isn't every device's: a Mac gets no IPv4 on an IPv6-only hotspot. What's saved for
    /// a device there comes first, and else what a new config would name there.
    func testTheEndpointToPutBackIsOneTheDeviceCanUse() throws {
        ipv6Only = true
        names = FakeHostName()
        var saved = WireGuardSetup.new()
        let name = HostName.name(for: saved.serverPublicKey)
        _ = saved.addPeer(name: "PC", host: hotspot)
        _ = saved.addPeer(name: "Mac", host: "2001:db8::1")
        _ = saved.addPeer(name: "iPad", host: "192.168.8.2") // added over Wi-Fi
        _ = saved.addPeer(name: "Old") // saved before Tether kept where it points
        makeSession(saved: saved)
        try share()
        XCTAssertEqual(session.wireGuardPeers.map { session.hotspotEndpoint(of: $0) },
                       ["172.20.10.1:51820", "[2001:db8::1]:51820", "\(name):51820", "\(name):51820"])
        XCTAssertEqual(session.usualHotspotEndpoint, "\(name):51820")
    }

    func testTheEndpointForWiFiIsTheNetworksAddress() throws {
        makeSession()
        XCTAssertNil(session.wifiEndpoint)
        try share()
        XCTAssertEqual(session.wifiEndpoint, "192.168.8.2:51820")
        session.stopWiFi()
        XCTAssertNil(session.wifiEndpoint)
    }

    // MARK: Internet over the Wi-Fi

    func testInternetGoingOutOverTheWiFiIsSaidWhileItDoes() throws {
        leavesFrom = network.address
        makeSession()
        join()
        session.watch()
        XCTAssertFalse(session.internetOverWiFi, "not sharing")
        try share()
        XCTAssertTrue(session.internetOverWiFi, "at once")
        XCTAssertTrue(session.sharing, "a notice only")
        leavesFrom = "10.44.1.2" // back to cellular, and iOS says the network changed
        session.checkVPN()
        XCTAssertFalse(session.internetOverWiFi)
        leavesFrom = network.address
        session.watch()
        XCTAssertTrue(session.internetOverWiFi)
        session.stopWiFi()
        XCTAssertFalse(session.internetOverWiFi)
        try share()
        XCTAssertTrue(session.internetOverWiFi)
        leave()
        XCTAssertFalse(session.internetOverWiFi)
    }

    /// Nor while the devices are kept out: then nothing goes out at all.
    func testInternetOverTheWiFiIsNotSaidWhileNothingGetsThrough() throws {
        leavesFrom = network.address
        makeSession()
        join()
        try share()
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertTrue(session.internetOverWiFi)
        server.totals = TrafficTotals(bytesUp: 0, bytesDown: 1_000)
        session.sampleTraffic()
        XCTAssertTrue(session.totalBlocked)
        XCTAssertFalse(session.internetOverWiFi)
    }

    func testNothingIsSaidOnTheHotspot() {
        leavesFrom = hotspot
        makeSession()
        address = hotspot
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertFalse(session.internetOverWiFi)
    }

    /// What goes back for the hotspot is still known after a relaunch.
    func testTheHotspotHostSurvivesSaving() throws {
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "Android", host: hotspot)
        saved.pointPeers([saved.peers[0].address], at: "192.168.8.2")
        let read = try JSONDecoder().decode(WireGuardSetup.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(read.peers[0].host, "192.168.8.2")
        XCTAssertEqual(read.peers[0].hotspotHost, hotspot)
    }

    /// Its keys stay. Until it connects its screen shows what to put in Endpoint. One on the name
    /// needs nothing.
    func testADeviceAddedOnTheHotspotIsToldItsAddressIsAnother() throws {
        names = FakeHostName()
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "Mac", host: hotspot)
        _ = saved.addPeer(name: "iPad", host: HostName.name(for: saved.serverPublicKey))
        makeSession(saved: saved)
        try share()
        XCTAssertEqual(session.wireGuardPeers.map { session.newConfig($0) }, [.oldAddress, nil])
    }
}

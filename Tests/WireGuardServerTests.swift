import Foundation
import TetherWG
import XCTest
@testable import TetherCore

/// WireGuardServer.swift through the C API into the real Go server (WireGuard/, linked as
/// TetherWG.xcframework's macOS slice). Traffic through the tunnel is tested in Go, where a real
/// WireGuard client exists. These cover the Swift side and the boundary: keys and strings going
/// in, errors and stats coming back.
@MainActor
final class WireGuardServerTests: XCTestCase {
    private var server: WireGuardServer!

    override func setUp() async throws {
        server = WireGuardServer()
    }

    override func tearDown() async throws {
        server.stop()
    }

    /// A UDP port nothing is using right now.
    private func freePort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { Darwin.close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, len)
            return getsockname(fd, $0, &len)
        } }
        return UInt16(bigEndian: a.sin_port)
    }

    @discardableResult
    private func start(_ setup: WireGuardSetup = .new()) throws -> UInt16 {
        let port = freePort()
        try server.start(hosts: ["127.0.0.1"], setup: setup, port: port)
        return port
    }

    func testItStartsAndStops() throws {
        try start()
        XCTAssertTrue(server.running)
        let s = server.snapshot()
        XCTAssertEqual(s.totals, TrafficTotals())
        XCTAssertTrue(s.connected.isEmpty)
        server.stop()
        XCTAssertFalse(server.running)
        XCTAssertEqual(server.snapshot().totals, TrafficTotals(), "a stopped server still answers with its carried counters")
    }

    /// A fresh snapshot comes through the C API like a plain one: from a running server its stats,
    /// from a stopped one the carried counters (#388). That it reads the handshakes first is tested in
    /// Go, which has a real client to make one.
    func testAFreshSnapshotComesThroughTheCAPI() throws {
        let port = try start()
        XCTAssertEqual(server.freshSnapshot().diagnostics, ServerDiagnostics(listening: ["127.0.0.1:\(port)"]))
        XCTAssertTrue(server.freshSnapshot().connected.isEmpty)
        server.stop()
        XCTAssertEqual(server.freshSnapshot(), server.snapshot())
    }

    /// The prefix for the VPN check (#277): none with no server, and from a running one a /96 at
    /// most a lookup later, whatever the Mac's network gives.
    func testTheNAT64PrefixComesFromTheRunningServer() async throws {
        XCTAssertNil(WireGuardServer.nat64Prefix())
        try start()
        var prefix = WireGuardServer.nat64Prefix()
        for _ in 0..<50 where prefix == "" {
            try await Task.sleep(for: .milliseconds(100))
            prefix = WireGuardServer.nat64Prefix()
        }
        XCTAssertEqual(prefix?.hasSuffix("/96"), true, "got \(prefix ?? "nil")")
        XCTAssertNotNil(Interfaces.nat64Probe(prefix: prefix))
        server.stop()
        XCTAssertNil(WireGuardServer.nat64Prefix())
    }

    /// On a carrier that gives the iPhone IPv6 only it listens on 172.20.10.1 and the IPv6 address (#98).
    func testItListensOnTwoAddresses() throws {
        try server.start(hosts: ["127.0.0.1", "::1"], setup: .new(), port: freePort())
        XCTAssertTrue(server.running)
    }

    func testStartingAgainReplacesTheServer() throws {
        try start()
        try start()
        XCTAssertTrue(server.running)
    }

    /// The permission goes to Go with the start and is renewed there. Loopback stands in for the Wi-Fi.
    func testAStartOnAWiFiNetworkTakesItsPermission() throws {
        let loopback = WiFiNetwork(name: "lo0", index: if_nametoindex("lo0"), address: "127.0.0.1", prefixLength: 8)
        let later = ContinuousClock.now + .seconds(40)
        let wifi = WiFiPermission(network: loopback, deadline: later)
        XCTAssertThrowsError(try server.renewWiFi(until: later)) // stopped
        try server.start(hosts: ["127.0.0.1"], setup: .new(), port: freePort(), wifi: wifi)
        XCTAssertTrue(server.running)
        XCTAssertNoThrow(try server.renewWiFi(until: later))
        try server.start(hosts: ["127.0.0.1"], setup: .new(), port: freePort())
        XCTAssertThrowsError(try server.renewWiFi(until: later), "the hotspot has no permission to renew")
    }

    /// Go gets a deadline, so time that passes on the way there isn't given back.
    func testADeadlineThatPassedIsRefused() throws {
        let loopback = WiFiNetwork(name: "lo0", index: if_nametoindex("lo0"), address: "127.0.0.1", prefixLength: 8)
        let passed = ContinuousClock.now - .seconds(1)
        XCTAssertThrowsError(try server.start(hosts: ["127.0.0.1"], setup: .new(), port: freePort(),
                                              wifi: WiFiPermission(network: loopback, deadline: passed)))
        XCTAssertFalse(server.running)
        try server.start(hosts: ["127.0.0.1"], setup: .new(), port: freePort(),
                         wifi: WiFiPermission(network: loopback, deadline: .now + .seconds(40)))
        XCTAssertThrowsError(try server.renewWiFi(until: passed))
    }

    /// The first decision on the way out goes with the start, later ones by themselves (#507).
    func testDecisionsOnTheWayOutGoToGo() async throws {
        let loopback = WiFiNetwork(name: "lo0", index: if_nametoindex("lo0"), address: "127.0.0.1", prefixLength: 8)
        func decision(_ generation: UInt64, _ route: EgressRoute, run: UInt64 = 1, in seconds: Int = 6) -> EgressDecision {
            EgressDecision(run: run, generation: generation, route: route, deadline: route == .off ? nil : .now + .seconds(seconds))
        }
        func refusal(_ decision: EgressDecision) async -> String? {
            await withCheckedContinuation { answered in server.setEgress(decision) { answered.resume(returning: $0) } }
        }
        func start(_ egress: EgressDecision?) throws {
            try server.start(hosts: ["127.0.0.1"], setup: .new(), port: freePort(),
                             wifi: WiFiPermission(network: loopback, deadline: .now + .seconds(40), egress: egress))
        }

        try start(decision(1, .off))
        for (generation, route) in [(2, .follow), (3, .pin(loopback.index)), (4, .blocked), (5, .off), (6, .pin(loopback.index))] as [(UInt64, EgressRoute)] {
            let refused = await refusal(decision(generation, route))
            XCTAssertNil(refused, "\(route)")
        }
        let older = await refusal(decision(5, .follow))
        XCTAssertEqual(older?.contains("older"), true, older ?? "nil")
        let other = await refusal(decision(7, .follow, run: 2))
        XCTAssertEqual(other?.contains("another run"), true, other ?? "nil")
        let passed = await refusal(decision(8, .follow, in: -1))
        XCTAssertEqual(passed?.contains("ran out"), true, passed ?? "nil")
        let nowhere = await refusal(decision(9, .pin(0)))
        XCTAssertEqual(nowhere?.contains("interface"), true, nowhere ?? "nil")

        XCTAssertThrowsError(try start(decision(10, .follow, in: -1)), "a start with a decision that ran out")
        XCTAssertFalse(server.running)
        let stopped = await refusal(decision(11, .follow))
        XCTAssertNotNil(stopped)

        try start(nil)
        let none = await refusal(decision(12, .follow))
        XCTAssertEqual(none?.contains("takes no route"), true, none ?? "nil")
    }

    func testAPermissionGoRefusesFailsTheStart() throws {
        let other = WiFiNetwork(name: "en0", index: 1, address: "192.168.8.2", prefixLength: 24)
        for network in [other, WiFiNetwork(name: "en0", index: 9999, address: "127.0.0.1", prefixLength: 8)] {
            XCTAssertThrowsError(try server.start(hosts: ["127.0.0.1"], setup: .new(), port: freePort(),
                                                  wifi: WiFiPermission(network: network, deadline: .now + .seconds(40))), "\(network)")
            XCTAssertFalse(server.running)
        }
    }

    func testAnAddressThatIsntOneIsAnError() {
        XCTAssertThrowsError(try server.start(hosts: ["not an address"], setup: .new(), port: freePort())) { error in
            XCTAssertTrue("\(error)".contains("ParseAddr"), "\(error)")
        }
        XCTAssertFalse(server.running)
    }

    /// Go reads 32 bytes behind the pointer, so a short key must never get that far.
    func testAShortServerKeyIsRefusedBeforeGo() {
        var setup = WireGuardSetup.new()
        setup.serverPrivateKey = Data(count: 16)
        XCTAssertThrowsError(try server.start(hosts: ["127.0.0.1"], setup: setup, port: freePort())) { error in
            XCTAssertTrue("\(error)".contains("32 bytes"))
        }
        XCTAssertFalse(server.running)
    }

    func testAPortInUseIsAnError() throws {
        let port = freePort()
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { Darwin.close(fd) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        XCTAssertEqual(bound, 0)
        XCTAssertThrowsError(try server.start(hosts: ["127.0.0.1"], setup: .new(), port: port)) { error in
            XCTAssertTrue("\(error)".contains("address already in use"), "\(error)")
        }
        XCTAssertFalse(server.running, "not left half started")
    }

    func testDevicesAreLetIn() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        _ = setup.addPeer(name: "Mac")
        try start(setup)
        _ = setup.addPeer(name: "Phone")
        XCTAssertNoThrow(try server.setPeers(setup))
        setup.removePeer(setup.peers[0].id)
        XCTAssertNoThrow(try server.setPeers(setup))
        XCTAssertNoThrow(try server.setPeers(WireGuardSetup.new()), "no devices at all is fine")
    }

    func testTheReadyDeviceIsLetInToo() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        setup.prepareReady()
        try start(setup)
        XCTAssertNoThrow(try server.setPeers(setup))
        setup.ready?.publicKey = Data(count: 16) // only checked if it's sent
        XCTAssertThrowsError(try server.setPeers(setup)) { error in
            XCTAssertTrue("\(error)".contains("32 bytes"), "\(error)")
        }
    }

    func testNoDeviceIsConnectedBeforeAHandshake() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        XCTAssertTrue(server.snapshot().connected.isEmpty, "stopped")
        try start(setup)
        let snap = server.snapshot()
        XCTAssertTrue(snap.connected.isEmpty, "the connected list comes back from Go, empty until a handshake")
        XCTAssertEqual(snap.peers[setup.peers[0].address], PeerStats(), "listed from Go, with nothing yet")
    }

    func testASetupGoRefusesComesBackAsAnError() throws {
        var setup = WireGuardSetup.new()
        let a = setup.addPeer(name: "iPad")!
        var b = setup.addPeer(name: "Mac")!
        setup.removePeer(b.id)
        b.address = a.address // two devices on one tunnel address
        setup.peers.append(b)
        try start()
        XCTAssertThrowsError(try server.setPeers(setup)) { error in
            XCTAssertTrue("\(error)".contains("repeats a key or address"), "\(error)")
        }
    }

    func testAStartWhosePeersFailIsUndone() {
        var setup = WireGuardSetup.new()
        let a = setup.addPeer(name: "iPad")!
        var b = setup.addPeer(name: "Mac")!
        setup.removePeer(b.id)
        b.address = a.address
        setup.peers.append(b)
        XCTAssertThrowsError(try server.start(hosts: ["127.0.0.1"], setup: setup, port: freePort()))
        XCTAssertFalse(server.running, "HotspotSession's watcher retries only a server that isn't running")
    }

    /// A refused list leaves the server running with the old one, which may still let in a removed
    /// device. So HotspotSession starts it again with the saved setup: a list it accepts runs, and one
    /// it refuses leaves it stopped (see `testAStartWhosePeersFailIsUndone`).
    func testARefusedListKeepsTheServerRunningAndAStartWithTheSavedSetupWorks() throws {
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "iPad")
        try start(saved)
        var refused = saved
        refused.peers[0].publicKey = Data(count: 5)
        XCTAssertThrowsError(try server.setPeers(refused))
        XCTAssertTrue(server.running, "still running with the list it had")
        try start(saved)
        XCTAssertTrue(server.running)
    }

    func testAShortDeviceKeyIsRefusedBeforeGo() throws {
        var setup = WireGuardSetup.new()
        var peer = setup.addPeer(name: "iPad")!
        setup.removePeer(peer.id)
        peer.publicKey = Data(count: 5)
        setup.peers.append(peer)
        try start()
        XCTAssertThrowsError(try server.setPeers(setup)) { error in
            XCTAssertTrue("\(error)".contains("32 bytes"))
        }
    }

    /// WireGuard/testdata/stats.json is the shape Go sends, with traffic and one of two devices
    /// connected: TestStatsMatchTheFixtureSwiftReads checks it against a live server.
    func testTheStatsGoSendsAreRead() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("WireGuard/testdata/stats.json")
        let stats = try WireGuardServer.Stats.read(Data(contentsOf: fixture))
        XCTAssertEqual(stats.totals, TrafficTotals(bytesUp: 1840, bytesDown: 5262))
        XCTAssertEqual(stats.connected, ["10.7.0.2"])
        XCTAssertEqual(stats.peers["10.7.0.2"], PeerStats(traffic: TrafficTotals(bytesUp: 1840, bytesDown: 5262), connected: true,
                                                          lastHandshake: Date(timeIntervalSince1970: 1_793_718_000),
                                                          endpoint: "172.20.10.3:51820", received: 6000))
        XCTAssertEqual(stats.peers["10.7.0.3"], PeerStats(), "never connected: no handshake, no endpoint")
        XCTAssertEqual(stats.stale, StaleConfig(kind: .device, at: Date(timeIntervalSince1970: 1_793_718_030), from: "172.20.10.9:51820"))
        XCTAssertEqual(stats.recentStale, [StaleConfig(kind: .device, at: Date(timeIntervalSince1970: 1_793_718_010), from: "172.20.10.4:51820"),
                                           StaleConfig(kind: .device, at: Date(timeIntervalSince1970: 1_793_718_030), from: "172.20.10.9:51820")])
        // The proxy's own counters and where it listens (#78).
        XCTAssertEqual(stats.proxy.open, 3)
        XCTAssertEqual(stats.proxy.served, ["172.20.10.3"])
        XCTAssertEqual(stats.proxy.addresses, ["172.20.10.1:8118", "[2607:fb90:1:2::5]:8118"])
        XCTAssertEqual(stats.proxy.traffic, TrafficTotals(bytesUp: 2210, bytesDown: 48210))
        // The Diagnostics screen's counters (#256).
        XCTAssertEqual(stats.diagnostics, ServerDiagnostics(listening: ["172.20.10.1:51820", "[2607:fb90:1:2::5]:51820"], udpIn: 42,
                                                            udpFrom: "172.20.10.3:51820", rejected: 2, replyFailed: 1,
                                                            replyError: "to 172.20.10.4:51820: sendto: no route to host", packetsIn: 31,
                                                            disallowed: 0, tcpTried: 4, tcpFailed: 1, udpFailed: 0, nat64: "64:ff9b::/96",
                                                            lastError: "TCP to 1.1.1.1:443: dial tcp 1.1.1.1:443: connect: connection refused"))

        // The iPad's link to this iPhone (#378).
        XCTAssertEqual(stats.probes, ["10.7.0.2": LinkQuality(sent: 20, got: 19, ping: 4.2, jitter: 1.1,
                                                              at: Date(timeIntervalSince1970: 1_793_718_040))])
        // The carrier (#378). The network comes from the iPhone's radio, not from Go.
        XCTAssertEqual(stats.carrier, CarrierQuality(target: "1.1.1.1", sent: 20, got: 19, ping: 38.4, jitter: 6.2, at: Date(timeIntervalSince1970: 1_793_718_045),
                                                     series: 3))
        // The config page's connection check (#524).
        XCTAssertEqual(stats.check, ServerCheck(id: 2, state: .done, internet: true, names: true))
    }

    /// No check yet, which is most of the time, or a state this app doesn't know.
    func testStatsWithoutACheckAreRead() throws {
        for check in ["", #","check":{"id":2,"state":"paused","internet":true,"names":true}"#] {
            let json = #"{"v":1,"up":1,"down":2,"peers":[]\#(check)}"#
            XCTAssertNil(try WireGuardServer.Stats.read(Data(json.utf8)).check, json)
        }
    }

    /// No route is read as such, a series running with none ended yet as measuring, and a server
    /// from before the carrier as nothing measured (#378).
    func testTheCarrierIsRead() throws {
        func carrier(_ json: String) throws -> CarrierQuality {
            try WireGuardServer.Stats.read(Data(#"{"v":1,"up":0,"down":0,"peers":[]\#(json)}"#.utf8)).carrier
        }
        XCTAssertEqual(try carrier(#","carrier":{"series":1,"running":0,"target":"1.1.1.1","measuring":false,"sent":0,"got":0,"pingMs":0,"jitterMs":0,"noRoute":true,"at":1793718045}"#),
                       CarrierQuality(target: "1.1.1.1", noRoute: true, at: Date(timeIntervalSince1970: 1_793_718_045), series: 1))
        XCTAssertEqual(try carrier(#","carrier":{"series":0,"running":1,"target":"","measuring":true,"sent":0,"got":0,"pingMs":0,"jitterMs":0,"noRoute":false,"at":0}"#),
                       CarrierQuality(measuring: true, running: 1))
        XCTAssertEqual(try carrier(#","carrier":{"series":0,"running":0,"target":"","measuring":false,"sent":0,"got":0,"pingMs":0,"jitterMs":0,"noRoute":false,"at":0}"#),
                       CarrierQuality(), "before any series")
        XCTAssertEqual(try carrier(""), CarrierQuality())
        XCTAssertEqual(try carrier(#","carrier":{"target":"1.1.1.1","measuring":false,"sent":20,"got":20,"pingMs":38,"jitterMs":6,"noRoute":false,"at":1793718045}"#),
                       CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 38, jitter: 6, at: Date(timeIntervalSince1970: 1_793_718_045)),
                       "a server from before series numbers")
    }

    /// The C export says no series on every error, a null target and a panic included, whatever the
    /// caller's value was before.
    func testACarrierProbeWithNoTargetSaysNoSeries() throws {
        try start()
        var series: Int32 = 73
        let error = TetherWGProbeCarrier(nil, Int32(CarrierQuality.count), Int32(CarrierQuality.everyMs), &series)
        XCTAssertNotNil(error)
        TetherWGFree(error)
        XCTAssertEqual(series, 0)
        series = 73
        TetherWGFree(TetherWGProbeCarrier(UnsafeMutablePointer(mutating: "2606:4700:4700::1111"), 20, 500, &series))
        XCTAssertEqual(series, 0)
    }

    /// Junk handshakes reach the Diagnostics screen through the C API as UDP in and rejected
    /// messages, with where the port listens. A stopped server has counted nothing (#256).
    func testTheDiagnosticsComeThroughTheCAPI() async throws {
        let port = try start()
        XCTAssertEqual(server.snapshot().diagnostics, ServerDiagnostics(listening: ["127.0.0.1:\(port)"]))
        knock(port, times: 2)
        // wireguard-go reads handshakes on its own goroutines.
        var d = ServerDiagnostics()
        for _ in 0..<100 where d.rejected < 2 {
            try await Task.sleep(for: .milliseconds(20))
            d = server.snapshot().diagnostics
        }
        XCTAssertEqual(d.udpIn, 2)
        XCTAssertEqual(d.rejected, 2)
        XCTAssertTrue(d.udpFrom.hasPrefix("127.0.0.1:"), d.udpFrom)
        var ended: [StatsServerCounts] = []
        server.onRunEnd = { ended.append($0) }
        server.stop()
        server.stop() // already stopped: no run ended
        XCTAssertEqual(ended, [StatsServerCounts(rejected: 2)], "the run's counts, as it ended (#430)")
        XCTAssertEqual(server.snapshot().diagnostics, ServerDiagnostics())
    }

    /// A device's screen shows where it connects from without the port (#73), and the session goes
    /// by the same address for where a device reaches Tether. Go sends netip's "ip:port", or
    /// "[ip]:port" for IPv6, with a zone for a link-local one. A config page client has no port.
    func testTheAddressAloneIsReadFromAnEndpoint() {
        let cases: [(endpoint: String?, address: String?, line: UInt)] = [
            ("172.20.10.2:52345", "172.20.10.2", #line),
            ("[2600:380:abcd::1]:52345", "2600:380:abcd::1", #line),
            ("[fe80::1%bridge100]:52345", "fe80::1", #line), // the zone names this iPhone's interface, not the device
            ("172.20.10.2", "172.20.10.2", #line), // a config page client
            ("2600:380:abcd::1", "2600:380:abcd::1", #line),
            ("fe80::1%en0", "fe80::1", #line), // a config page client on a link-local address
            (nil, nil, #line),
            ("", nil, #line),
            ("not an address", nil, #line),
            ("example.com:51820", nil, #line),
            ("300.20.10.2:52345", nil, #line),
            ("[2600:380:abcd::1", nil, #line),
            ("[2600:380:abcd::1]junk", nil, #line),
            ("[]:52345", nil, #line),
        ]
        for c in cases {
            XCTAssertEqual(PeerStats.address(c.endpoint), c.address, line: c.line)
        }
    }

    /// Go sends an empty kind until a config that no longer works knocks, see stale.go.
    func testNoStaleConfigUntilOneKnocks() throws {
        func stale(_ json: String) throws -> StaleConfig? {
            try WireGuardServer.Stats.read(Data(#"{"v":1,"up":0,"down":0,"peers":[],\#(json)}"#.utf8)).stale
        }
        XCTAssertNil(try stale(#""stale":{"kind":"","at":0}"#))
        XCTAssertEqual(try stale(#""stale":{"kind":"server","at":7,"from":""}"#), StaleConfig(kind: .server, at: Date(timeIntervalSince1970: 7)),
                       "a config for other server keys says nowhere")
        XCTAssertEqual(try stale(#""stale":{"kind":"server","at":7}"#), StaleConfig(kind: .server, at: Date(timeIntervalSince1970: 7)))
        XCTAssertEqual(try stale(#""stale":{"kind":"device","at":7,"from":"[2001:db8::5]:51820"}"#),
                       StaleConfig(kind: .device, at: Date(timeIntervalSince1970: 7), from: "[2001:db8::5]:51820"))
        XCTAssertNil(try stale(#""stale":{"kind":"router","at":7}"#), "a kind this app doesn't know says nothing")
    }

    /// A config made for other server keys knocks with handshakes that fail wireguard-go's mac1 check,
    /// and so do junk handshakes. Two of them reach the snapshot, and they go with the server.
    func testAKnockReachesTheSnapshotAndGoesWithTheServer() async throws {
        let port = try start()
        XCTAssertNil(server.snapshot().stale)
        knock(port, times: 2)
        // wireguard-go reads handshakes on its own goroutines.
        var stale: StaleConfig?
        for _ in 0..<100 where stale == nil {
            try await Task.sleep(for: .milliseconds(20))
            stale = server.snapshot().stale
        }
        XCTAssertEqual(stale?.kind, .server)
        XCTAssertEqual(server.snapshot().recentStale.map(\.kind), [.server], "the config page reads the recent ones (#63)")
        server.stop()
        XCTAssertNil(server.snapshot().stale, "a stopped server knows of no knock")
        XCTAssertEqual(server.snapshot().recentStale, [])
    }

    /// Junk handshakes, as a config made for other server keys sends: a handshake initiation is type 1
    /// and 148 bytes long, and zeroes for the rest fail wireguard-go's mac1 check.
    private func knock(_ port: UInt16, times: Int) {
        var initiation = [UInt8](repeating: 0, count: 148)
        initiation[0] = 1
        send(initiation, to: port, times: times)
    }

    private func send(_ packet: [UInt8], to port: UInt16, times: Int) {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { Darwin.close(fd) }
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); to.sin_family = sa_family_t(AF_INET)
        to.sin_port = port.bigEndian
        to.sin_addr.s_addr = inet_addr("127.0.0.1")
        for _ in 0..<times {
            let sent = withUnsafePointer(to: &to) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            XCTAssertEqual(sent, packet.count)
        }
    }

    /// The server's own lines come back through the C API for the shared log, with their times, and
    /// they're taken once. See golog.go. A packet of a type WireGuard doesn't have is a line no other
    /// test makes: one that came in the last minute would be counted, not kept.
    func testTheServersLinesComeBackThroughTheCAPI() async throws {
        let port = try start()
        _ = WireGuardServer.takeLog()
        let before = Date()
        var packet = [UInt8](repeating: 0, count: 32)
        packet[0] = 9
        send(packet, to: port, times: 1)
        let unknown = "go: Received message with unknown type"
        var lines: [DebugLog.Line] = []
        for _ in 0..<100 where !lines.contains(where: { $0.text == unknown }) {
            try await Task.sleep(for: .milliseconds(20))
            lines += WireGuardServer.takeLog()
        }
        let knocked = try XCTUnwrap(lines.first { $0.text == unknown }, "\(lines)")
        XCTAssertGreaterThanOrEqual(knocked.at.timeIntervalSince(before), -0.01)
        XCTAssertLessThanOrEqual(knocked.at.timeIntervalSinceNow, 0.01)
        XCTAssertFalse(lines.contains { $0.text.contains("Routine:") }, "the goroutines' noise is left out")
        XCTAssertFalse(WireGuardServer.takeLog().contains(knocked), "taken once")
    }

    /// WireGuard/testdata/log.json is the shape Go sends: TestLogMatchesTheFixtureSwiftReads checks it
    /// against the live log.
    func testTheLogGoSendsIsRead() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("WireGuard/testdata/log.json")
        XCTAssertEqual(try WireGuardServer.ServerLog.read(Data(contentsOf: fixture)), [
            DebugLog.Line(at: Date(timeIntervalSince1970: 1_793_786_553.12), text: "go: 3 earlier lines were lost"),
            DebugLog.Line(at: Date(timeIntervalSince1970: 1_793_786_553.12), text: "go: Interface state was Down, requested Up, now Up"),
            DebugLog.Line(at: Date(timeIntervalSince1970: 1_793_786_554), text: "go: device 10.7.0.2 - Received handshake initiation"),
        ])
    }

    func testALogOfAnotherShapeIsRefused() {
        XCTAssertThrowsError(try WireGuardServer.ServerLog.read(Data(#"{"v":2,"lines":[]}"#.utf8))) { error in
            XCTAssertEqual("\(error)", "version 2, this app reads 1")
        }
        XCTAssertThrowsError(try WireGuardServer.ServerLog.read(Data(#"{"v":1,"text":"x"}"#.utf8)))
    }

    func testStatsOfAnotherShapeAreRefused() {
        XCTAssertThrowsError(try WireGuardServer.Stats.read(Data(#"{"v":2,"up":1,"down":1,"peers":[]}"#.utf8))) { error in
            XCTAssertEqual("\(error)", "version 2, this app reads 1")
        }
        XCTAssertThrowsError(try WireGuardServer.Stats.read(Data(#"{"v":2,"bytes":1}"#.utf8))) { error in
            XCTAssertEqual("\(error)", "version 2, this app reads 1", "the version is read first, whatever else changed")
        }
        XCTAssertThrowsError(try WireGuardServer.Stats.read(Data(#"{"up":1,"down":1,"connected":[]}"#.utf8)),
                             "the shape from before versions")
    }

    func testAStatsKeyAddedLaterIsSkipped() throws {
        let json = #"{"v":1,"up":1,"down":2,"peers":[{"address":"10.7.0.2","connected":true,"up":1,"down":2,"handshake":5,"endpoint":"","paused":true}],"new":0}"#
        XCTAssertEqual(try WireGuardServer.Stats.read(Data(json.utf8)).connected, ["10.7.0.2"])
        XCTAssertNil(try WireGuardServer.Stats.read(Data(json.utf8)).stale, "no stale key, no stale config")
        XCTAssertEqual(try WireGuardServer.Stats.read(Data(json.utf8)).recentStale, [], "no recent key, none")
        XCTAssertEqual(try WireGuardServer.Stats.read(Data(json.utf8)).diagnostics, ServerDiagnostics(), "no diag key, nothing counted")
        let partial = #"{"v":1,"up":0,"down":0,"peers":[{"address":"10.7.0.2","connected":true,"up":0,"down":0,"handshake":5,"endpoint":""}],"diag":{"udpIn":3}}"#
        XCTAssertEqual(try WireGuardServer.Stats.read(Data(partial.utf8)).diagnostics, ServerDiagnostics(udpIn: 3), "a key missing in diag reads as 0")
        XCTAssertEqual(try WireGuardServer.Stats.read(Data(partial.utf8)).connected, ["10.7.0.2"], "and the devices still read")
    }

    func testTheDeviceListIsTheMessageGoReads() throws {
        let message = WireGuardServer.ConfigMessage(peers: [.init(key: Data(repeating: 7, count: 32), address: "10.7.0.2")])
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any]
        XCTAssertEqual(json?["v"] as? Int, 1)
        let peer = (json?["peers"] as? [[String: Any]])?.first
        XCTAssertEqual(peer?["key"] as? String, Data(repeating: 7, count: 32).base64EncodedString())
        XCTAssertEqual(peer?["address"] as? String, "10.7.0.2")
        XCTAssertNil(json?["dns"], "none given, none sent")
    }

    /// Where lookups to 10.7.0.1 go (#100), a DoH URL or plain servers, never both.
    func testTheDeviceListCarriesTheDNS() throws {
        func dns(_ upstream: DNSChoice.Upstream) throws -> [String: Any]? {
            let message = WireGuardServer.ConfigMessage([], dns: upstream)
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any]
            return json?["dns"] as? [String: Any]
        }
        let doh = try dns(.doh(URL(string: "https://dns.controld.com/abcd1234")!))
        XCTAssertEqual(doh?["doh"] as? String, "https://dns.controld.com/abcd1234")
        XCTAssertNil(doh?["udp"])
        let plain = try dns(.servers(["1.1.1.1", "1.0.0.1"]))
        XCTAssertEqual(plain?["udp"] as? [String], ["1.1.1.1", "1.0.0.1"])
        XCTAssertNil(plain?["doh"])
    }

    /// The local networks setting is always in the message, so Go never falls back to letting the
    /// devices in (#230).
    func testTheDeviceListCarriesTheLocalNetworksSetting() throws {
        func blockLocal(_ message: WireGuardServer.ConfigMessage) throws -> Bool? {
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any]
            return json?["blockLocal"] as? Bool
        }
        XCTAssertEqual(try blockLocal(WireGuardServer.ConfigMessage([], blockLocal: true)), true)
        XCTAssertEqual(try blockLocal(WireGuardServer.ConfigMessage([], blockLocal: false)), false)
        XCTAssertEqual(try blockLocal(WireGuardServer.ConfigMessage([])), false, "sent when not given")
    }

    /// Go takes the proxy (#78) at start and in a change.
    func testGoTakesTheProxy() throws {
        let server = WireGuardServer()
        defer { server.stop() }
        var setup = WireGuardSetup.new()
        setup.turnProxy(on: true)
        XCTAssertNoThrow(try server.start(hosts: ["127.0.0.1"], setup: setup, port: freePort()))
        setup.pausePeer(try XCTUnwrap(setup.proxy?.id), .byYou)
        XCTAssertNoThrow(try server.setPeers(setup))
        setup.turnProxy(on: false)
        XCTAssertNoThrow(try server.setPeers(setup))
    }

    /// Go takes the setting at start and in a change.
    func testTheServerTakesTheLocalNetworksSetting() throws {
        let server = WireGuardServer()
        defer { server.stop() }
        XCTAssertNoThrow(try server.start(hosts: ["127.0.0.1"], setup: .new(), blockLocal: true, port: freePort()))
        XCTAssertNoThrow(try server.setPeers(.new(), blockLocal: false))
        XCTAssertNoThrow(try server.setPeers(.new(), blockLocal: true))
    }

    /// Go reads both kinds, at start and in a change.
    func testTheServerTakesEachKindOfDNS() throws {
        let server = WireGuardServer()
        defer { server.stop() }
        let setup = WireGuardSetup.new()
        XCTAssertNoThrow(try server.start(hosts: ["127.0.0.1"], setup: setup, dns: .doh(URL(string: "https://dns.controld.com/abcd1234")!),
                                          port: freePort()))
        XCTAssertNoThrow(try server.setPeers(setup, dns: .servers(["9.9.9.9", "149.112.112.112"])))
        XCTAssertThrowsError(try server.setPeers(setup, dns: .servers(["10.7.0.1"])), "a server lookups can't reach")
    }

    /// A device removed while the hotspot is off drops what it used then, so the next device given its
    /// address starts from zero (#75 counts each device's data by these numbers).
    func testADeviceRemovedWhileStoppedDropsWhatItUsed() throws {
        var carried = CarriedDevices()
        carried.absorb(["10.7.0.2": PeerStats(traffic: TrafficTotals(bytesUp: 10, bytesDown: 100))])
        let server = WireGuardServer(carriedDevices: carried)
        var setup = WireGuardSetup.new()
        let ipad = try XCTUnwrap(setup.addPeer(name: "iPad"))
        XCTAssertEqual(ipad.address, "10.7.0.2")
        try server.setPeers(setup)
        XCTAssertEqual(server.snapshot().peers["10.7.0.2"]?.traffic, TrafficTotals(bytesUp: 10, bytesDown: 100), "kept while it's there")
        setup.removePeer(ipad.id)
        try server.setPeers(setup)
        XCTAssertNil(server.snapshot().peers["10.7.0.2"])
    }

    func testSetPeersBeforeStartDoesNothing() {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        XCTAssertNoThrow(try server.setPeers(setup))
        XCTAssertFalse(server.running)
    }

    /// Where the config page listens goes to Go, which opens it to the devices there (#27). Go's
    /// tests cover the traffic. An address Go can't read is logged.
    func testThePagesAddressesReachGo() throws {
        var logged: [String] = []
        server = WireGuardServer(log: { logged.append($0) })
        server.setPage(["127.0.0.1"]) // stopped: nothing to tell
        try start()
        server.setPage(["127.0.0.1", "::1"])
        server.setPage([])
        XCTAssertEqual(logged, [])
        server.setPage(["not an address"])
        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(logged.first?.contains("page address") == true, "\(logged)")
    }

    /// A device's link is measured through the C API (#378), and Go's traffic tests cover the pings.
    /// What Go refuses, an address no device has or one that isn't an address, is logged. A stopped
    /// server has nothing to measure or stop.
    func testAProbeReachesGoAndARefusalIsLogged() throws {
        var logged: [String] = []
        server = WireGuardServer(log: { logged.append($0) })
        server.probe("10.7.0.2")
        server.stopProbes()
        XCTAssertEqual(logged, [], "stopped: nothing to tell")
        try start()
        server.probe("10.7.0.2")
        server.probe("iPad")
        XCTAssertEqual(logged.count, 2)
        XCTAssertTrue(logged.first?.contains("not a device") == true, "\(logged)")
        XCTAssertTrue(logged.last?.contains("isn't an IPv4 address") == true, "\(logged)")
        server.stopProbes()
        XCTAssertEqual(server.snapshot().probes, [:])
    }

    /// The carrier is measured through the C API (#378), and Go's tests cover the pings. Each series
    /// comes back with its number, a request while one runs with the running one's, and one Go refuses,
    /// an address that isn't IPv4, with none, logged. A series shows as measuring until stopCarrier or
    /// stopProbes ends it, and a stopped server has nothing to measure or stop.
    func testACarrierProbeReachesGoAndARefusalIsLogged() throws {
        var logged: [String] = []
        server = WireGuardServer(log: { logged.append($0) })
        XCTAssertEqual(server.probeCarrier("1.1.1.1"), 0)
        server.stopCarrier()
        XCTAssertEqual(logged, [], "stopped: nothing to tell")
        try start()
        XCTAssertEqual(server.probeCarrier("2606:4700:4700::1111"), 0)
        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(logged.first?.contains("isn't an IPv4 address") == true, "\(logged)")
        XCTAssertEqual(server.probeCarrier("127.0.0.1"), 1) // this Mac, not the internet
        XCTAssertEqual(server.probeCarrier("127.0.0.1"), 1, "the running one")
        XCTAssertEqual(server.snapshot().carrier, CarrierQuality(measuring: true, running: 1))
        server.stopCarrier()
        XCTAssertEqual(server.snapshot().carrier, CarrierQuality(), "stopped before it ended: nothing measured")
        XCTAssertEqual(server.probeCarrier("127.0.0.1"), 2)
        XCTAssertTrue(server.snapshot().carrier.measuring)
        server.stopProbes()
        XCTAssertEqual(server.snapshot().carrier, CarrierQuality(), "leaving the screen ends it too")
        XCTAssertEqual(logged.count, 1)
    }

    func testFreeingMemoryIsSafeStoppedOrRunning() throws {
        server.freeMemory()
        try start()
        server.freeMemory()
        XCTAssertTrue(server.running)
    }
}

import XCTest
@testable import TetherCore

/// HotspotSession with a fake server, keep-alive sound, hotspot and clock: what Model does each
/// watcher round and sample, without UIKit, Go or a real hotspot.
@MainActor
final class HotspotSessionTests: XCTestCase {
    private let hotspot = "172.20.10.1"
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let locked = WireGuardProblem.keysLocked
    private let couldntStart = WireGuardProblem.couldNotStart

    private var server: FakeServer!
    private var sound: FakeSound!
    private var page: FakePage!
    private var secrets: FlakySecrets!
    private var devices: WireGuardDevices!
    private var address: String?
    private var ipv6Only = false
    private var idleAfter = IdleStop.After.never
    private var batteryLevel = LowBatteryStop.Level.never
    private var battery = LowBatteryStop.Battery.unknown
    /// Whether each battery read asked for monitoring, see `HotspotSession.battery`.
    private var batteryMonitor: [Bool] = []
    private var dns = DNSChoice.Upstream.servers(["1.1.1.1", "1.0.0.1"])
    private var blockLocal = true
    private var vpn: String?
    private var onlyFamily: Interfaces.Family?
    private var noIPv6Route: Interfaces.NoIPv6Route?
    /// The VPN the route to each address goes through, see `Interfaces.vpn(toward:)`.
    private var vpnToward: [String: String] = [:]
    private var onlyThroughVPN = false
    /// mDNS for the iPhone's name, nil for none, see `HostName`.
    private var names: FakeHostName?
    /// Continue on the screen before iOS asks for Local Network access, see `LocalNetworkIntro`.
    private var introduced = true
    /// Whether the hotspot had an IPv6 address before, see `HotspotAddressKeeper.hadIPv6`.
    private var hadIPv6 = true
    /// The data line's radio, see `RadioReading.dataRadio`.
    private var radio: String? = "CTRadioAccessTechnologyNR"
    private let usageDefaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "HotspotSessionTests.usage")!
        defaults.removePersistentDomain(forName: "HotspotSessionTests.usage")
        return defaults
    }()
    /// Where the last stop is saved, see `LastStop`. Emptied before each test: XCTest makes every
    /// test's instance before running the first, so an initializer would empty it only once.
    private let noteDefaults = UserDefaults(suiteName: "HotspotSessionTests.notes")!

    override func setUp() async throws {
        try await super.setUp()
        noteDefaults.removePersistentDomain(forName: "HotspotSessionTests.notes")
    }
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var session: HotspotSession!
    private var knocker: FakeKnocker!

    /// `saved` is a setup already in the Keychain at launch.
    private func makeSession(sceneActive: Bool = true, locked: Bool = false, saved: WireGuardSetup? = nil,
                             cellular: @escaping @MainActor () -> String = { "" }, log: @escaping @MainActor (String) -> Void = { _ in }) {
        server = FakeServer()
        sound = FakeSound()
        page = FakePage()
        secrets = FlakySecrets()
        secrets.failing = locked
        secrets.data = saved.flatMap { try? JSONEncoder().encode($0) }
        devices = WireGuardDevices(secrets: secrets)
        knocker = FakeKnocker()
        session = HotspotSession(devices: devices, server: server, keepAlive: sound, page: page,
                                 sceneActive: sceneActive, hotspotAddress: { [unowned self] in address },
                                 carrierIPv6Only: { [unowned self] in ipv6Only }, idleStopAfter: { [unowned self] in idleAfter },
                                 lowBatteryStop: { [unowned self] in batteryLevel },
                                 battery: { [unowned self] monitor in batteryMonitor.append(monitor); return monitor ? battery : .unknown },
                                 dns: { [unowned self] in dns }, blockLocal: { [unowned self] in blockLocal }, usageDefaults: usageDefaults,
                                 noteDefaults: noteDefaults, now: { [unowned self] in now }, hostName: names, hadIPv6: { [unowned self] in hadIPv6 }, cellular: cellular, radio: { [unowned self] in radio }, knocker: knocker,
                                 internetVPN: { [unowned self] in Interfaces.Reading(vpn: vpn, onlyFamily: onlyFamily, noIPv6Route: noIPv6Route) }, vpnToward: { [unowned self] in vpnToward[$0] }, onlyThroughVPN: { [unowned self] in onlyThroughVPN }, tunnels: { [unowned self] in tunnels }, log: log)
        session.localNetworkIntroduced = { [unowned self] in introduced }
    }

    private func minutes(_ m: Double) -> Date { start.addingTimeInterval(m * 60) }

    // MARK: Session summaries (#430)

    private var statsFolder: URL!
    private var statsCenter: StatsCenter!
    private let statsTransport = FakeStatsTransport(statuses: [200])

    /// A real recorder on a temporary folder, so these see the rows the session's events make. Again,
    /// it's a relaunch: the folder stays.
    private func recordStats() {
        if statsFolder == nil {
            statsFolder = FileManager.default.temporaryDirectory.appendingPathComponent("HotspotSessionTests-\(UUID().uuidString)")
            UserDefaults(suiteName: "HotspotSessionTests.stats")!.removePersistentDomain(forName: "HotspotSessionTests.stats")
            addTeardownBlock { [statsFolder] in try? FileManager.default.removeItem(at: statsFolder!) }
        }
        statsCenter = StatsCenter(defaults: UserDefaults(suiteName: "HotspotSessionTests.stats")!,
                                  queue: StatsQueue(url: statsFolder.appendingPathComponent("stats-queue.json")),
                                  config: StatsConfig(url: "https://example.supabase.co/functions/v1/ingest", key: "sb_publishable_test"),
                                  appVersion: "1.17.0", transport: statsTransport, now: start)
        statsCenter.markNoteShown()
        let recorder = StatsRecorder(center: statsCenter, url: statsFolder.appendingPathComponent("stats-session.json"),
                                     source: StatsSource(appVersion: "1.17.0", osVersion: "26.1", deviceType: "iPhone17,1"), now: now)
        session.onStats = { recorder.record($0, $1) }
    }

    private var rows: [StatsSession] {
        statsCenter.rows.compactMap { if case let .session(row) = $0 { row } else { nil } }
    }

    func testEachStopSaysItsReason() {
        idleAfter = .tenMinutes
        makeSession(sceneActive: false)
        recordStats()
        address = hotspot
        session.wake(byYou: true)
        session.watch()
        now = minutes(10)
        session.watch()
        XCTAssertEqual(rows.map(\.endReason), [.idle])

        idleAfter = .never
        batteryLevel = .twenty
        session.wake(byYou: true)
        battery = LowBatteryStop.Battery(percent: 20, charging: false)
        session.watch()
        XCTAssertEqual(rows.map(\.endReason), [.idle, .lowBattery])

        batteryLevel = .unplugged
        battery = LowBatteryStop.Battery(percent: 90, charging: true)
        session.wake(byYou: true)
        session.watch()
        battery.charging = false
        session.watch()
        XCTAssertEqual(rows.map(\.endReason), [.idle, .lowBattery, .unplugged])

        batteryLevel = .never
        session.wake(byYou: true)
        session.stopNow()
        XCTAssertEqual(rows.map(\.endReason), [.idle, .lowBattery, .unplugged, .byYou], "stopped, then started: each its own")
    }

    func testAHotspotThatGoesIsToldAfterThreeMinutesAndAnAddressChangeIsOneSession() {
        makeSession()
        recordStats()
        address = hotspot
        session.watch()
        now = minutes(1)
        address = "172.20.10.3"
        session.watch()
        now = minutes(6)
        address = nil
        session.watch()
        now = minutes(8)
        session.watch()
        XCTAssertEqual(rows, [])
        now = minutes(9)
        session.watch()
        XCTAssertEqual(rows.map(\.endReason), [.hotspotOff])
        XCTAssertEqual(rows.map(\.serverRestarts), [1])
        XCTAssertEqual(rows.map(\.length), [.from5To30Minutes])
    }

    func testAFailedStartIsNoSessionUntilItWorks() {
        makeSession()
        recordStats()
        server.startError = FakePage.Failure()
        address = hotspot
        session.watch()
        now = minutes(20)
        session.watch()
        server.startError = nil
        session.watch()
        now = minutes(21)
        session.stopNow() // nothing while on screen
        session.leftScreen()
        session.stopNow()
        XCTAssertEqual(rows.map(\.serverRestarts), [0])
        XCTAssertEqual(rows.map(\.length), [.under5Minutes])
    }

    /// Each run's counters start from zero, and are taken as it ends, read by a round or not: by a
    /// restore, a reset, devices the server refuses, and the stop at the end.
    func testEveryRunsCountersAreKept() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        recordStats()
        address = hotspot
        session.watch()
        server.diagnostics = ServerDiagnostics(rejected: 1)
        XCTAssertTrue(session.restoreWireGuard(saved))
        server.diagnostics = ServerDiagnostics(tcpTried: 100, tcpFailed: 15)
        server.refusedAddress = ipad.address
        session.dnsChanged() // the server refuses the list, and can't start again with it
        XCTAssertFalse(server.running)
        server.refusedAddress = nil
        server.diagnostics = ServerDiagnostics()
        session.watch()
        server.diagnostics = ServerDiagnostics(udpFailed: 2)
        session.resetWireGuard()
        server.diagnostics = ServerDiagnostics(tcpTried: 100)
        session.leftScreen()
        session.stopNow()
        XCTAssertEqual(rows.map(\.handshakesRejected), [true])
        XCTAssertEqual(rows.map(\.tcpFailedShare), [.from1To10], "15 of 200: over 10% of the refused run alone")
        XCTAssertEqual(rows.map(\.udpSendFailed), [true])
        XCTAssertEqual(rows.map(\.serverRestarts), [3])
    }

    func testDevicesConnectedAndGoneAreCountedButNotPausedOnes() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        let pc = try XCTUnwrap(saved.addPeer(name: "PC"))
        makeSession(sceneActive: false, saved: saved)
        recordStats()
        address = hotspot
        session.wake(byYou: true)
        server.connected = [ipad.address, pc.address]
        session.watch()
        session.pauseWireGuardDevice(pc.id)
        session.watch()
        session.callOn = { true }
        server.connected = []
        now = minutes(1)
        session.watch()
        now = minutes(4)
        session.watch()
        session.stopNow()
        XCTAssertEqual(rows.map(\.devicesPeak), [.two])
        XCTAssertEqual(rows.map(\.drops), [1], "the iPad, not the paused PC")
        XCTAssertEqual(rows.map(\.dropsInCall), [1])
        XCTAssertEqual(rows.map(\.dropsInBackground), [1])
    }

    /// Paused or removed, a device seen gone is off the file at once: iOS may end Tether before the
    /// next round.
    func testAPauseOrRemovalTakesAPendingDropOffTheFileAtOnce() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        let pc = try XCTUnwrap(saved.addPeer(name: "PC"))
        let tv = try XCTUnwrap(saved.addPeer(name: "TV"))
        let mac = try XCTUnwrap(saved.addPeer(name: "Mac"))
        makeSession(sceneActive: false, saved: saved)
        recordStats()
        address = hotspot
        session.wake(byYou: true)
        server.connected = [ipad.address, pc.address, tv.address, mac.address]
        server.peerTraffic = [tv.address: TrafficTotals(bytesUp: 0, bytesDown: 2_000)]
        session.watch()
        server.connected = []
        now = minutes(1)
        session.watch()
        session.pauseWireGuardDevice(ipad.id)
        XCTAssertTrue(session.removeWireGuardDevice(pc.id))
        XCTAssertTrue(session.setLimit(tv.id, 1_000)) // over it, so paused at once
        now = minutes(10)
        recordStats() // ended before another round
        XCTAssertEqual(rows.map(\.drops), [1], "the Mac, which is only gone")
    }

    func testTheSoundGivingUpIsToldAtOnceAndKeptThroughARelaunch() {
        makeSession(sceneActive: false)
        recordStats()
        address = hotspot
        session.wake(byYou: true)
        session.watch()
        sound.counts = SoundCounts(interruptions: 1, gaveUp: 1)
        sound.onGaveUp?() // iOS may suspend Tether before the next round
        recordStats()
        XCTAssertEqual(rows.map(\.keepaliveFailed), [true])
        XCTAssertEqual(rows.map(\.audioInterruptions), [1])
    }

    /// Nothing reads who is connected between leaving the screen and the next round, which mustn't
    /// read as every device gone, should Tether be ended then.
    func testMovingToTheBackgroundLosesNoDevice() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        recordStats()
        address = hotspot
        server.connected = [ipad.address]
        session.watch()
        session.sampleTraffic()
        session.watch()
        session.leftScreen()
        session.enteredBackground()
        recordStats()
        XCTAssertEqual(rows.map(\.devicesPeak), [.one])
        XCTAssertEqual(rows.map(\.drops), [0])
    }

    /// The server stops with the hotspot on, and only a later round can start it again (#333).
    func testAServerStoppedForUnreadableDevicesEndsItsSessionAfterThreeMinutes() throws {
        makeSession()
        recordStats()
        address = hotspot
        session.syncWithHotspot()
        let peer = try XCTUnwrap(devices.connectReady())
        secrets.savesFail = true
        devices.reset()
        server.refusedAddress = peer.address
        session.dnsChanged()
        XCTAssertFalse(server.running)
        now = minutes(10)
        session.watch()
        XCTAssertEqual(rows.map(\.endReason), [.unknown])
        XCTAssertEqual(rows.map(\.length), [.under5Minutes])
    }

    /// What went through after the last read, before a restart, is in a session iOS then ends.
    func testARestartKeepsTheRunsLastTraffic() throws {
        makeSession()
        recordStats()
        address = hotspot
        session.watch()
        session.sampleTraffic()
        server.totals = TrafficTotals(bytesUp: 1_000_000_000, bytesDown: 1_000_000_000)
        server.proxyTraffic = TrafficTotals(bytesUp: 1, bytesDown: 1)
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup)))
        recordStats() // ended before another read
        XCTAssertEqual(rows.map(\.data), [.from1To10GB])
        XCTAssertEqual(rows.map(\.proxyUsed), [true])
    }

    func testAStopAtUnpluggedCountsTheDeviceReadThatRound() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        batteryLevel = .unplugged
        battery = LowBatteryStop.Battery(percent: 90, charging: true)
        makeSession(sceneActive: false, saved: saved)
        recordStats()
        address = hotspot
        session.wake(byYou: true)
        session.watch()
        server.connected = [ipad.address]
        battery.charging = false
        session.watch()
        XCTAssertEqual(rows.map(\.endReason), [.unplugged])
        XCTAssertEqual(rows.map(\.devicesPeak), [.one])
    }

    /// A new address restarts the server, and the list on screen is still the old run's until it's
    /// read again: that mustn't bring back a device that's gone.
    func testAnAddressChangeKeepsWhenADeviceWasFirstGone() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        recordStats()
        address = hotspot
        server.connected = [ipad.address]
        session.watch()
        session.sampleTraffic()
        session.watch()
        session.callOn = { true }
        server.connected = []
        address = "172.20.10.3"
        session.watch()
        session.callOn = { false }
        session.sampleTraffic()
        session.watch()
        now = minutes(4)
        session.watch()
        session.leftScreen()
        session.stopNow()
        XCTAssertEqual(rows.map(\.drops), [1])
        XCTAssertEqual(rows.map(\.dropsInCall), [1])
    }

    /// Nothing that names a device, a network or a site gets into a row, the request or the file, not
    /// from the server's texts, the devices' names or a typed DNS server.
    func testNoNameAddressOrKeyGetsIntoTheRows() async throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "Vik's iPad"))
        dns = .servers(["192.0.2.53"])
        makeSession(sceneActive: false, saved: saved)
        session.dnsChoice = { .controlD }
        recordStats()
        address = hotspot
        session.wake(byYou: true)
        server.connected = [ipad.address]
        server.endpoints = [ipad.address: "172.20.10.2:51820"]
        server.diagnostics = ServerDiagnostics(listening: ["172.20.10.1:51820"], rejected: 1, replyError: "write udp 10.0.0.9: secret.example.com",
                                               tcpTried: 1, tcpFailed: 1, lastError: "dial tcp 203.0.113.7:443 (abc123.dns.controld.com)")
        session.watch()
        now = minutes(2)
        session.watch()
        let file = try String(contentsOf: statsFolder.appendingPathComponent("stats-session.json"), encoding: .utf8)
        session.stopNow()
        _ = await statsCenter.send(now: now)
        let body = String(decoding: try XCTUnwrap(statsTransport.bodies.first), as: UTF8.self)
        XCTAssertTrue(body.contains(#""dns":"controld""#), body)
        for text in [file, body] {
            for secret in ["Vik", "iPad", "172.20.10", "10.0.0.9", "203.0.113", "192.0.2", "example", "controld.com", "abc123",
                           ipad.id.uuidString, ipad.address, ipad.publicKey.base64EncodedString()] {
                XCTAssertFalse(text.contains(secret), "\(secret) in \(text)")
            }
        }
    }

    // MARK: The hotspot

    func testTheServerFollowsTheHotspot() {
        makeSession()
        // Each row is one watcher round: the hotspot address it sees, then where the server listens.
        let rounds: [(address: String?, running: Bool, starts: [String], line: UInt)] = [
            (nil, false, [], #line),
            (hotspot, true, [hotspot], #line),
            (hotspot, true, [hotspot], #line), // no restart while it stays
            ("172.20.10.3", true, [hotspot, "172.20.10.3"], #line), // a new address, a new server
            (nil, false, [hotspot, "172.20.10.3"], #line),
            (hotspot, true, [hotspot, "172.20.10.3", hotspot], #line),
        ]
        for round in rounds {
            address = round.address
            session.syncWithHotspot()
            XCTAssertEqual(session.running, round.running, line: round.line)
            XCTAssertEqual(session.sharing, round.running, line: round.line)
            XCTAssertEqual(server.running, round.running, line: round.line)
            XCTAssertEqual(server.starts, round.starts, line: round.line)
        }
    }

    /// A new hotspot address restarts the server in one round, so no read sees it stop. The proxy's
    /// stats say it's a new run, whose served list starts empty, see ProxyProgress (#285).
    func testARestartGivesTheProxyStatsANewRun() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        let first = session.proxyStats.run
        address = "172.20.10.3"
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertNotEqual(session.proxyStats.run, first)
    }

    func testTheHotspotAddressIsOnABridgeInTheHotspotSubnet() {
        let cases: [(interfaces: [String], hotspot: String?, line: UInt)] = [
            ([], nil, #line),
            (["en0: 192.168.1.5"], nil, #line),
            (["bridge100: 172.20.10.1"], "172.20.10.1", #line),
            (["bridge100: 192.168.2.1"], nil, #line), // another bridge, a Mac's Internet Sharing say
            (["en2: 172.20.10.4"], nil, #line), // this iPhone on someone else's hotspot
            (["en0: 10.0.0.2", "bridge101: 192.168.64.1", "bridge100: 172.20.10.1"], "172.20.10.1", #line),
        ]
        for c in cases {
            XCTAssertEqual(Interfaces.hotspotAddress(in: c.interfaces), c.hotspot, line: c.line)
        }
    }

    /// A carrier that gives the iPhone IPv6 only gives the hotspot's devices no IPv4 either, so they
    /// reach the iPhone at its IPv6 address on the same bridge (#58). Everyone else keeps 172.20.10.1.
    func testOnAnIPv6OnlyCarrierTheHotspotAddressIsIPv6() {
        let v6 = "2607:fb91:88a2:e822:2c2a:d4de:6d26:71e2"
        let bridge = ["bridge100: 172.20.10.1", "bridge100: fe80::c416:8fff:feae:9664%bridge100", "bridge100: \(v6)"]
        let cases: [(interfaces: [String], hotspot: String?, line: UInt)] = [
            (bridge + ["pdp_ip0: 2607:fb90:1::2"], v6, #line), // no IPv4 from the carrier
            (bridge, v6, #line),
            (bridge + ["pdp_ip0: 192.0.0.4"], v6, #line), // a CLAT's address isn't IPv4 from the carrier
            (bridge + ["pdp_ip0: 10.20.30.40"], "172.20.10.1", #line), // dual stack, as before
            (bridge + ["pdp_ip1: 10.170.0.9"], v6, #line), // only pdp_ip0 is read: another is often VoLTE's
            (bridge + ["pdp_ip0: 192.0.0.8"], "172.20.10.1", #line), // just past the CLAT's range
            (["bridge100: 172.20.10.1", "bridge100: fe80::1%bridge100"], "172.20.10.1", #line), // no IPv6 to give
            (["bridge100: 172.20.10.1", "bridge101: \(v6)"], "172.20.10.1", #line), // another bridge's
            (["bridge101: \(v6)"], nil, #line), // no hotspot
        ]
        for c in cases {
            XCTAssertEqual(Interfaces.hotspotAddress(in: c.interfaces), c.hotspot, line: c.line)
        }
    }

    /// A new IPv6 address on the bridge, a temporary one say, doesn't move Tether while the one it
    /// listens on is still there.
    func testTheIPv6AddressInUseIsKeptWhileTheBridgeHasIt() {
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a2:e822::b", c = "2607:fb91:88a2:e822::c"
        let both = ["bridge100: 172.20.10.1", "bridge100: \(a)", "bridge100: \(b)"]
        XCTAssertEqual(Interfaces.hotspotAddress(in: both), a)
        XCTAssertEqual(Interfaces.hotspotAddress(in: both, keeping: b), b)
        XCTAssertEqual(Interfaces.hotspotAddress(in: ["bridge100: 172.20.10.1", "bridge100: \(c)"], keeping: b), c, "gone, so a new one")
        XCTAssertEqual(Interfaces.hotspotAddress(in: both + ["pdp_ip0: 10.20.30.40"], keeping: b), "172.20.10.1", "IPv4 is back")
    }

    /// The IPv6 address in use is kept through the hotspot going off and on and a relaunch, while the
    /// bridge has it, since the devices set up there point at it (#65). 172.20.10.1 never changes, so
    /// it isn't kept.
    func testTheIPv6AddressInUseIsKeptAcrossARelaunch() {
        let defaults = UserDefaults(suiteName: "HotspotSessionTests")!
        defaults.removePersistentDomain(forName: "HotspotSessionTests")
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a2:e822::b"
        var interfaces = ["bridge100: 172.20.10.1", "bridge100: \(a)", "pdp_ip0: 10.20.30.40"]
        let keeper = HotspotAddressKeeper(defaults: defaults) { interfaces }
        XCTAssertEqual(keeper.address(), "172.20.10.1")
        XCTAssertNil(defaults.string(forKey: HotspotAddressKeeper.key), "nothing kept on a usual carrier")
        XCTAssertFalse(keeper.hadIPv6())
        interfaces = ["bridge100: 172.20.10.1", "bridge100: \(a)"]
        XCTAssertEqual(keeper.address(), a)
        XCTAssertTrue(keeper.hadIPv6())
        interfaces = []
        XCTAssertNil(keeper.address(), "the hotspot went")
        interfaces = ["bridge100: 172.20.10.1", "bridge100: \(b)", "bridge100: \(a)"]
        XCTAssertEqual(keeper.address(), a, "back, with another address listed first")
        let relaunched = HotspotAddressKeeper(defaults: defaults) { interfaces }
        XCTAssertEqual(relaunched.address(), a, "and after a relaunch")
        interfaces = ["bridge100: 172.20.10.1", "bridge100: \(b)"]
        XCTAssertEqual(relaunched.address(), b, "gone, so a new one")
        interfaces += ["pdp_ip0: 10.20.30.40"]
        XCTAssertEqual(relaunched.address(), "172.20.10.1", "IPv4 is back")
        XCTAssertEqual(defaults.string(forKey: HotspotAddressKeeper.key), b, "only IPv6 is kept")
        defaults.removePersistentDomain(forName: "HotspotSessionTests")
    }

    /// On an IPv6-only hotspot everything a device is given points at the iPhone's IPv6 address: the
    /// server, the page, the QR code's config and the downloaded one.
    func testOnAnIPv6HotspotEverythingPointsAtTheIPv6Address() throws {
        makeSession()
        let v6 = "2607:fb91:88a2:e822:2c2a:d4de:6d26:71e2"
        XCTAssertEqual(session.deviceHost, hotspot)
        address = v6
        session.syncWithHotspot()
        XCTAssertEqual(server.starts, ["\(hotspot),\(v6)"])
        XCTAssertEqual(page.starts, ["\(hotspot),\(v6):80"])
        XCTAssertEqual(session.deviceHost, v6)
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = [\(v6)]:51820\n"))
        XCTAssertTrue(body(page.ask(.config(), from: "2607:fb91:88a2:e822:1868:49e0:74e1:bee3")).contains("Endpoint = [\(v6)]:51820\n"))
        address = nil
        session.syncWithHotspot()
        XCTAssertEqual(session.deviceHost, hotspot, "the usual address while there's no hotspot")
    }

    /// The session's page answers in the visitor's language, whatever the iPhone's is.
    func testThePageAnswersInTheVisitorsLanguage() {
        makeSession()
        XCTAssertTrue(body(page.ask(.page, language: "de")).contains(#"<html lang="de" dir="ltr">"#))
        XCTAssertTrue(body(page.ask(.page)).contains(#"<html lang="en" dir="ltr">"#))
    }

    /// A Mac takes no IPv4 on an IPv6-only hotspot, but a Windows PC does, and reaches 172.20.10.1
    /// (#98). So Tether listens there too, and a computer that downloads over IPv4 gets a config for
    /// 172.20.10.1, which never changes. The page shows that address first.
    func testOnAnIPv6HotspotAComputerWithIPv4Gets172_20_10_1() throws {
        makeSession()
        let v6 = "2607:fb91:88a2:e822::a"
        XCTAssertEqual(session.pageHosts, [hotspot], "before the hotspot, the usual address")
        address = v6
        session.syncWithHotspot()
        XCTAssertEqual(session.pageHosts, [hotspot, v6])
        XCTAssertEqual(session.deviceHost, v6, "the QR code: iPhones and iPads take no IPv4 there either")
        session.openAddWindow()
        XCTAssertTrue(body(page.ask(.config(), from: "172.20.10.2")).contains("Endpoint = 172.20.10.1:51820\n"))
        XCTAssertTrue(body(page.ask(.config(), from: "2607:fb91:88a2:e822::99")).contains("Endpoint = [\(v6)]:51820\n"))
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot, v6])

        address = hotspot // IPv4 from the carrier again: only 172.20.10.1
        session.syncWithHotspot()
        XCTAssertEqual(session.pageHosts, [hotspot])
        XCTAssertEqual(server.starts, ["\(hotspot),\(v6)", hotspot])
    }

    /// On an IPv6-only carrier the hotspot comes back with 172.20.10.1 before its IPv6 address. Tether
    /// listens on the IPv6 address too once it shows up, with no restart, so the devices keep their
    /// sessions (#219). Everything a device is given then points at the IPv6 address.
    func testAnIPv6AddressThatShowsUpLaterIsListenedOnWithoutARestart() {
        makeSession()
        let v6 = "2607:fb91:88a2:e822::a"
        address = hotspot
        session.syncWithHotspot()
        var changes = 0
        session.willChange = { changes += 1 }
        address = v6
        session.syncWithHotspot()
        XCTAssertGreaterThan(changes, 0, "the screen shows the new addresses")
        XCTAssertEqual(server.starts, [hotspot], "no restart")
        XCTAssertEqual(server.listens, ["\(hotspot),\(v6)"])
        XCTAssertTrue(server.running)
        XCTAssertEqual(page.starts.last, "\(hotspot),\(v6):80")
        XCTAssertEqual(session.pageHosts, [hotspot, v6])
        XCTAssertEqual(session.deviceHost, v6)
        session.syncWithHotspot()
        XCTAssertEqual(server.listens.count, 1, "once")
    }

    /// An IPv6 address the server can't listen on yet doesn't restart it, which would fail on that
    /// address too and drop every device. It keeps 172.20.10.1 and tries again each round.
    func testAnIPv6AddressThatCantBeListenedOnYetIsTriedAgainWithoutARestart() {
        makeSession()
        let v6 = "2607:fb91:88a2:e822::a"
        address = hotspot
        session.syncWithHotspot()
        server.listenError = FakeServer.Failure()
        address = v6
        session.syncWithHotspot()
        session.syncWithHotspot()
        XCTAssertEqual(server.starts, [hotspot], "no restart")
        XCTAssertEqual(server.listens.count, 2, "tried each round")
        XCTAssertEqual(session.pageHosts, [hotspot])
        server.listenError = nil
        session.syncWithHotspot()
        XCTAssertEqual(server.starts, [hotspot])
        XCTAssertEqual(session.pageHosts, [hotspot, v6])
    }

    /// A config for 172.20.10.1 keeps working through a new IPv6 address, and back on a usual carrier.
    /// One for the old IPv6 address doesn't.
    func testAConfigFor172_20_10_1NeverNeedsANewOne() throws {
        makeSession()
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        _ = page.ask(.config(), from: "172.20.10.2")
        _ = page.ask(.config(), from: "2607:fb91:88a2:e822::99")
        let (overV4, overV6) = (session.wireGuardPeers[0], session.wireGuardPeers[1])
        let rounds: [(address: String?, v4: Bool, v6: Bool, line: UInt)] = [
            (a, false, false, #line),
            (b, false, true, #line),
            (hotspot, false, true, #line),
            (a, false, false, #line),
        ]
        for round in rounds {
            address = round.address
            session.syncWithHotspot()
            XCTAssertEqual(session.needsNewConfig(overV4), round.v4, line: round.line)
            XCTAssertEqual(session.needsNewConfig(overV6), round.v6, line: round.line)
        }
    }

    /// The server tells where each device's last handshake came from, so a connected device points
    /// at the address it reached, whichever it was given, the QR code's device too.
    func testAConnectedDevicePointsAtTheAddressItReached() throws {
        makeSession()
        let v6 = "2607:fb91:88a2:e822::a"
        address = v6
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        server.connected = [scanned.address]
        server.endpoints = [scanned.address: "172.20.10.3:51820"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot])
        server.endpoints = [scanned.address: "[2607:fb91:88a2:e822::99]:51820"]
        session.leftScreen()
        session.watch() // the background read
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [v6])
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.peers.map(\.host), [v6], "saved")
    }

    /// A connected device's screen shows where its handshake comes from, the address alone (#73).
    /// None while the server doesn't say, and none while it's paused or gone, though a paused
    /// device's tunnel is up and the server still says.
    func testAConnectedDeviceConnectsFromItsHandshakesAddress() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNil(session.connectsFrom(of: scanned.id), "never connected")
        server.connected = [scanned.address]
        session.sampleTraffic()
        XCTAssertNil(session.connectsFrom(of: scanned.id), "connected, but the server doesn't say from where")
        server.endpoints = [scanned.address: "172.20.10.2:52345"]
        session.sampleTraffic()
        XCTAssertEqual(session.connectsFrom(of: scanned.id), "172.20.10.2")
        server.endpoints = [scanned.address: "[2600:380:abcd::1]:52345"]
        session.sampleTraffic()
        XCTAssertEqual(session.connectsFrom(of: scanned.id), "2600:380:abcd::1")
        session.pauseWireGuardDevice(scanned.id)
        session.sampleTraffic()
        XCTAssertNil(session.connectsFrom(of: scanned.id), "paused, with its tunnel up")
        session.resumeWireGuardDevice(scanned.id)
        session.sampleTraffic()
        XCTAssertEqual(session.connectsFrom(of: scanned.id), "2600:380:abcd::1")
        server.connected = []
        session.sampleTraffic()
        XCTAssertNil(session.connectsFrom(of: scanned.id), "gone")
    }

    /// Before a device joins, the hotspot has no bridge, so there's no IPv6 address to give yet. The
    /// carrier's interface, pdp_ip0, usually the data line, already says whether there will be IPv4 (#64).
    func testTheCarrierIsIPv6OnlyWhenTheInternetHasNoIPv4() {
        let v6 = "2607:fb90:1::2"
        let cases: [(interfaces: [String], ipv6Only: Bool, line: UInt)] = [
            ([], false, #line), // no cellular, the simulator say
            (["en0: 192.168.1.5", "en0: 2001:db8::5"], false, #line), // Wi-Fi only
            (["pdp_ip0: \(v6)"], true, #line),
            (["pdp_ip0: \(v6)", "pdp_ip0: 192.0.0.4"], true, #line), // a CLAT's address isn't IPv4 from the carrier
            (["pdp_ip0: \(v6)", "pdp_ip1: 10.170.0.9"], true, #line), // only pdp_ip0 is read: another is often VoLTE's
            (["pdp_ip0: \(v6)", "pdp_ip0: 10.20.30.40"], false, #line), // dual stack
            (["pdp_ip0: 10.20.30.40"], false, #line),
            (["pdp_ip0: fe80::1%pdp_ip0"], false, #line), // link-local only, not online yet
            (["pdp_ip1: \(v6)"], false, #line), // only pdp_ip0 is read
        ]
        for c in cases {
            XCTAssertEqual(Interfaces.carrierIPv6Only(in: c.interfaces), c.ipv6Only, line: c.line)
        }
    }

    /// On an IPv6-only carrier nothing is handed out before a device joins the hotspot: 172.20.10.1
    /// can't be reached there, and the IPv6 address comes with the hotspot (#64).
    func testOnAnIPv6OnlyCarrierThereIsNoConfigBeforeTheHotspot() throws {
        ipv6Only = true
        makeSession()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNil(session.deviceHost, "known from the start")
        XCTAssertNil(session.wireGuardConfig(for: ready))
        let v6 = "2607:fb91:88a2:e822:2c2a:d4de:6d26:71e2"
        address = v6
        session.syncWithHotspot()
        XCTAssertEqual(session.deviceHost, v6)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = [\(v6)]:51820\n"))
        address = nil
        session.syncWithHotspot()
        XCTAssertNil(session.deviceHost, "the hotspot went")
        var changes = 0
        session.willChange = { changes += 1 }
        ipv6Only = false // IPv4 is back
        session.syncWithHotspot()
        XCTAssertEqual(session.deviceHost, hotspot)
        XCTAssertEqual(changes, 1, "the screen hears of it")
        session.syncWithHotspot()
        XCTAssertEqual(changes, 1, "and only when it changes")
    }

    /// Sharing with nothing moving, a sample and a watcher round change nothing on screen, so nothing
    /// redraws every second (#166).
    func testNothingIsPublishedWhenNothingChanged() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        server.connected = [scanned.address]
        session.sampleTraffic()
        session.sampleTraffic()
        var changes = 0
        session.willChange = { changes += 1 }
        now = now.addingTimeInterval(1)
        session.sampleTraffic()
        session.syncWithHotspot()
        session.dnsChanged() // publishes the setup, the same as before
        XCTAssertEqual(changes, 0)
    }

    /// Flown to another time zone mid-run, the month ends at the new zone's midnight, not the launch
    /// zone's (#163).
    func testTheMonthFollowsATimeZoneChange() throws {
        let before = NSTimeZone.default
        defer { NSTimeZone.default = before }
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        makeSession()
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        var london = Calendar(identifier: .gregorian)
        london.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        now = try XCTUnwrap(london.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 23, minute: 30)))
        XCTAssertEqual(session.nextReset, london.date(from: DateComponents(year: 2026, month: 12, day: 1)))
    }

    // MARK: Where a device's config points (#65)

    /// A device keeps the address Tether listened on when it connected with the QR code or downloaded its config.
    func testADeviceKeepsTheAddressItsConfigPointsAt() throws {
        makeSession()
        let v6 = "2607:fb91:88a2:e822::a"
        address = v6
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        server.connected = [scanned.address]
        session.sampleTraffic()
        XCTAssertEqual(page.ask(.config(), from: "2607:fb91:88a2:e822::99").status, .ok)
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [v6, v6])
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.peers.map(\.host), [v6, v6], "saved")
        XCTAssertFalse(session.wireGuardPeers.contains { session.needsNewConfig($0) })
    }

    /// A new IPv6 address, from a new cellular session say, leaves a config pointing at the old one.
    /// It says so while Tether listens somewhere else, and not while the hotspot is off, where it isn't known.
    func testADeviceWhoseConfigPointsAtAnOldAddressNeedsANewOne() throws {
        makeSession()
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        _ = page.ask(.config(), from: "2607:fb91:88a2:e822::99")
        let peer = try XCTUnwrap(session.wireGuardPeers.first)
        let rounds: [(address: String?, needsNewConfig: Bool, line: UInt)] = [
            (a, false, #line),
            (nil, false, #line),
            (b, true, #line),
            (hotspot, true, #line), // IPv4 is back, and the config still points at a
            (a, false, #line),
        ]
        for round in rounds {
            address = round.address
            session.syncWithHotspot()
            XCTAssertEqual(session.needsNewConfig(peer), round.needsNewConfig, line: round.line)
        }
    }

    /// On a usual carrier the address is always 172.20.10.1, so no device ever needs a new config.
    /// Every config names Tether's own address as its DNS server, whatever is picked in Settings: the QR
    /// code's and a download from the page. Tether asks the server picked at that moment, so a change
    /// reaches every device at once (#121).
    func testEveryNewConfigAsksTetherForDNS() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("\nDNS = 10.7.0.1\n"))
        dns = .servers(["94.140.14.14", "94.140.15.15"])
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("\nDNS = 10.7.0.1\n"))
        XCTAssertTrue(body(page.ask(.config())).contains("\nDNS = 10.7.0.1\n"))
    }

    /// Where Tether sends lookups to 10.7.0.1 goes with each start and each change of the setting.
    func testTheServerFollowsTheDNSSetting() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(server.lastDNS, .servers(["1.1.1.1", "1.0.0.1"]), "at start")
        let controlD = DNSChoice.Upstream.doh(URL(string: "https://dns.controld.com/abcd1234")!)
        dns = controlD
        session.dnsChanged()
        XCTAssertEqual(server.lastDNS, controlD)
        dns = .servers(["9.9.9.9", "149.112.112.112"])
        session.dnsChanged()
        XCTAssertEqual(server.lastDNS, .servers(["9.9.9.9", "149.112.112.112"]))
    }

    /// Whether the devices reach the iPhone's local networks goes with each start and each change (#230).
    func testTheServerFollowsTheLocalNetworksSetting() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(server.lastBlockLocal, true, "at start")
        blockLocal = false
        session.localNetworksChanged()
        XCTAssertEqual(server.lastBlockLocal, false)
        blockLocal = true
        session.localNetworksChanged()
        XCTAssertEqual(server.lastBlockLocal, true)
    }

    /// Each device's data this month comes from its counters, on screen and in the background, and
    /// is saved at most once a minute, so it's there after a relaunch (#75).
    func testEachDevicesDataThisMonthIsCountedAndSaved() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        server.connected = [scanned.address]
        server.peerTraffic = [scanned.address: TrafficTotals(bytesUp: 10, bytesDown: 1000)]
        session.sampleTraffic()
        XCTAssertEqual(session.usage(of: scanned.id).thisMonth, TrafficTotals(bytesUp: 10, bytesDown: 1000))
        server.peerTraffic = [scanned.address: TrafficTotals(bytesUp: 20, bytesDown: 3000)]
        session.leftScreen()
        session.watch() // the background read
        XCTAssertEqual(session.usage(of: scanned.id).thisMonth, TrafficTotals(bytesUp: 20, bytesDown: 3000))
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).of(scanned.id, at: now, calendar: .current).thisMonth,
                       TrafficTotals(bytesUp: 10, bytesDown: 1000), "saved at the first read, not again within the minute")
        now = now.addingTimeInterval(61)
        session.watch()
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).of(scanned.id, at: now, calendar: .current).thisMonth,
                       TrafficTotals(bytesUp: 20, bytesDown: 3000))
    }

    /// While the Keychain is locked the setup lists no devices, which mustn't drop what they used.
    func testALockedSetupKeepsEachDevicesData() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        var usage = MonthlyUsage()
        usage.record([ipad.id: TrafficTotals(bytesUp: 1, bytesDown: 2)], at: now, calendar: .current)
        usage.save(to: usageDefaults)
        makeSession(locked: true, saved: saved)
        session.saveUsage()
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults), usage)
        secrets.failing = false
        session.syncWithHotspot() // unlocked: the setup is read
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, TrafficTotals(bytesUp: 1, bytesDown: 2))
    }

    /// What a device used after the last read still counts when the hotspot goes.
    func testDataUsedJustBeforeTheHotspotGoesIsCounted() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        server.connected = [scanned.address]
        server.peerTraffic = [scanned.address: TrafficTotals(bytesUp: 10, bytesDown: 1000)]
        session.sampleTraffic()
        server.peerTraffic = [scanned.address: TrafficTotals(bytesUp: 30, bytesDown: 5000)] // after that read
        address = nil
        session.syncWithHotspot()
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).of(scanned.id, at: now, calendar: .current).thisMonth,
                       TrafficTotals(bytesUp: 30, bytesDown: 5000))
    }

    /// When a device last connected outlives the hotspot going (#73). Sharing stops the server before
    /// its last read, and a stopped server knows no handshake, so the date kept is the last read's.
    func testTheLastConnectedTimeOutlivesTheHotspotGoing() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNil(session.lastConnected(of: scanned.id), "never connected")
        server.connected = [scanned.address]
        server.handshakes = [scanned.address: minutes(-1)]
        session.sampleTraffic()
        XCTAssertEqual(session.lastConnected(of: scanned.id), minutes(-1))
        server.handshakes = [scanned.address: minutes(0)] // after that read, gone with the server
        address = nil
        session.syncWithHotspot()
        XCTAssertEqual(session.lastConnected(of: scanned.id), minutes(-1))
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).lastConnected(scanned.id), minutes(-1), "saved, for a relaunch")
    }

    /// A removed device's data goes with it.
    func testARemovedDevicesDataIsDropped() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        server.connected = [scanned.address]
        server.peerTraffic = [scanned.address: TrafficTotals(bytesUp: 10, bytesDown: 1000)]
        session.sampleTraffic()
        XCTAssertTrue(session.removeWireGuardDevice(scanned.id))
        XCTAssertEqual(session.usage(of: scanned.id), MonthlyUsage.Usage())
    }

    func testOnAUsualCarrierNoDeviceNeedsANewConfig() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        server.connected = [scanned.address]
        session.sampleTraffic()
        _ = page.ask(.config())
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot, hotspot])
        for address in [nil, hotspot] {
            self.address = address
            session.syncWithHotspot()
            XCTAssertFalse(session.wireGuardPeers.contains { session.needsNewConfig($0) })
        }
    }

    /// A device saved before Tether kept where its config points isn't told to add itself again: that
    /// isn't known. Once it connects, it points where Tether listens, after a relaunch too.
    func testADeviceSavedWithoutAnAddressLearnsItWhenItConnects() throws {
        var saved = WireGuardSetup.new()
        let old = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        XCTAssertFalse(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)), "not known is fine")
        server.connected = [old.address]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [a])
        server.connected = [] // its config can't reach b
        address = b
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertTrue(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)))

        let again = HotspotSession(devices: WireGuardDevices(secrets: secrets), server: FakeServer(), keepAlive: FakeSound(),
                                   page: FakePage(), sceneActive: true, hotspotAddress: { [unowned self] in address },
                                   now: { [unowned self] in now })
        again.syncWithHotspot()
        XCTAssertTrue(again.needsNewConfig(try XCTUnwrap(again.wireGuardPeers.first)), "after a relaunch too")
    }

    /// The server listens on one address only, so a device that connects points there, its config
    /// changed by hand say, and isn't told to add itself again.
    func testADeviceThatConnectsPointsWhereTetherListens() throws {
        makeSession()
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        _ = page.ask(.config(), from: "2607:fb91:88a2:e822::99")
        let peer = try XCTUnwrap(session.wireGuardPeers.first)
        address = b
        session.syncWithHotspot()
        XCTAssertTrue(session.needsNewConfig(peer))
        server.connected = [peer.address]
        session.leftScreen()
        session.watch() // the background read
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [b])
        XCTAssertFalse(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)))
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.peers.map(\.host), [b], "saved")
    }

    /// A device that is connected reaches Tether, so it isn't told otherwise, even when where it
    /// points now can't be saved.
    func testAConnectedDeviceNeverNeedsANewConfig() throws {
        makeSession()
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        _ = page.ask(.config(), from: "2607:fb91:88a2:e822::99")
        let peer = try XCTUnwrap(session.wireGuardPeers.first)
        address = b
        session.syncWithHotspot()
        secrets.savesFail = true
        server.connected = [peer.address]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [a], "not saved")
        XCTAssertFalse(session.needsNewConfig(peer))
    }

    // MARK: The iPhone's name on IPv6 (#65)

    private func name() -> String { HostName.name(for: devices.setup.serverPublicKey) }

    /// On an IPv6 hotspot every config names the iPhone, the QR code and the page's download alike,
    /// and mDNS keeps the name pointing at the IPv6 address through a new cellular session, so no
    /// device needs a new config. The page has no second link for a Mac.
    func testOnAnIPv6HotspotEveryConfigGivesTheNameThatFollowsTheAddress() throws {
        names = FakeHostName()
        makeSession()
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        let name = name()
        XCTAssertEqual(names?.changes, ["\(name) \(a)"], "the name answers with the address Tether listens on")
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = \(name):51820\n"), "the QR code and the file")
        let v6Client = "2607:fb91:88a2:e822::99"
        XCTAssertFalse(body(page.ask(.page, from: v6Client)).contains("Tether-Mac.conf"))
        XCTAssertTrue(body(page.ask(.config(), from: v6Client)).contains("Endpoint = \(name):51820\n"), "an iPad in Safari, or a Mac")
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [name])
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.peers.map(\.host), [name], "saved")

        address = b // a new cellular session
        session.syncWithHotspot()
        XCTAssertEqual(names?.changes.last, "\(name) \(b)")
        XCTAssertEqual(session.wireGuardPeers.map { session.needsNewConfig($0) }, [false])
        address = nil
        session.syncWithHotspot()
        XCTAssertEqual(names?.changes.last, "\(name) -", "taken down with the hotspot")
    }

    /// On an IPv6-only carrier the config names the iPhone before the hotspot has its IPv6 address,
    /// and before the hotspot is on, so a Mac given the file for a computer then doesn't get
    /// 172.20.10.1, which it can't reach there. The page is shown by its addresses only, and none
    /// with the hotspot off. Without mDNS, or before the Local Network screen, there's no name.
    func testOnAnIPv6OnlyCarrierTheConfigNamesTheIPhoneBeforeItsIPv6Address() throws {
        names = FakeHostName()
        ipv6Only = true
        makeSession()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = \(name()):51820\n"), "hotspot off")
        XCTAssertEqual(session.pageHosts, [], "off: nothing answers the name or the page yet")
        address = hotspot // the bridge before the first device brings the IPv6 address
        session.syncWithHotspot()
        let config = try XCTUnwrap(session.wireGuardConfig(for: ready))
        XCTAssertTrue(config.contains("Endpoint = \(name()):51820\n"), config)
        XCTAssertFalse(config.contains("# Where .local"), "no IPv6 address to give yet")
        XCTAssertEqual(session.pageHosts, [hotspot], "the page by its address, not the name")

        names = nil
        makeSession()
        session.openAddWindow()
        XCTAssertNil(session.wireGuardConfig(for: try XCTUnwrap(session.wireGuardReady)), "no name and no reachable address")
        names = FakeHostName()
        introduced = false
        makeSession()
        session.openAddWindow()
        XCTAssertNil(session.wireGuardConfig(for: try XCTUnwrap(session.wireGuardReady)), "before the Local Network screen nothing answers it")
    }

    /// On an IPv6-only carrier whose hotspot never had an IPv6 address, the name may never be answered:
    /// the bridge can stay on 172.20.10.1 (the data line with IPv4 on another pdp). So until it has one,
    /// a config keeps the address, as before the name, and names the iPhone once the address comes.
    func testWithoutAnIPv6AddressBeforeTheConfigKeepsTheAddressUntilOneComes() throws {
        names = FakeHostName()
        ipv6Only = true
        hadIPv6 = false
        makeSession()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNil(session.wireGuardConfig(for: ready), "hotspot off: no reachable address and no name yet")
        address = hotspot
        session.syncWithHotspot()
        for _ in 0..<10 { now += 60; session.syncWithHotspot() }
        let config = try XCTUnwrap(session.wireGuardConfig(for: ready))
        XCTAssertTrue(config.contains("Endpoint = \(hotspot):51820\n"), config)
        address = "2607:fb91:88a2:e822::a"
        session.syncWithHotspot()
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = \(name()):51820\n"), "named once the IPv6 address comes")
    }

    /// A config that names the iPhone carries the IPv6 address Tether listens on now as a comment, for a
    /// device that can't look .local names up, never one from an earlier hotspot, which a router that
    /// swaps the lines couldn't reach. Never 172.20.10.1 either: a Mac gets no IPv4 there (#58).
    func testTheCommentedAddressIsOnlyTheCurrentOne() throws {
        names = FakeHostName()
        ipv6Only = true
        makeSession()
        let a = "2607:fb91:88a2:e822::a"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        let on = try XCTUnwrap(session.wireGuardConfig(for: ready))
        XCTAssertTrue(on.contains("\n# Where .local names don't work: Endpoint = [\(a)]:51820\nEndpoint = \(name()):51820\n"), on)
        XCTAssertFalse(on.contains("172.20.10.1"), on)
        address = nil // the hotspot goes; the next cellular session has another address
        session.syncWithHotspot()
        let off = try XCTUnwrap(session.wireGuardConfig(for: ready))
        XCTAssertTrue(off.contains("Endpoint = \(name()):51820\n"))
        XCTAssertFalse(off.contains("# Where .local"), off)
    }

    /// Android's code and file have 172.20.10.1, also on an IPv6 hotspot where the others name the
    /// iPhone, with the same key and tunnel address and no comment to leave out of the code.
    func testAndroidsConfigHas172WhereTheOthersNameTheIPhone() throws {
        names = FakeHostName()
        ipv6Only = true
        makeSession()
        address = "2607:fb91:88a2:e822::a"
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        let others = try XCTUnwrap(session.wireGuardConfig(for: ready))
        let android = session.androidConfig(for: ready)
        XCTAssertTrue(others.contains("Endpoint = \(name()):51820\n"), others)
        XCTAssertEqual(android, devices.setup.clientConfig(for: ready, host: hotspot))
        XCTAssertTrue(android.contains("PrivateKey = \(ready.privateKey.base64EncodedString())\n"), android)
        XCTAssertEqual(WireGuardSetup.qrText(android), android, "the code and the file are the same")
    }

    /// An Android phone that scans its code reaches Tether over IPv4, so it's saved on 172.20.10.1,
    /// even after the sheet showed the code that names the iPhone, and never needs a new config.
    func testAnAndroidPhoneIsSavedOn172AndNeverNeedsANewConfig() throws {
        names = FakeHostName()
        ipv6Only = true
        makeSession()
        address = "2607:fb91:88a2:e822::a"
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        _ = session.wireGuardConfig(for: ready)
        _ = session.androidConfig(for: ready)
        server.connected = [ready.address]
        server.endpoints = [ready.address: "172.20.10.4:41234"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot])
        server.connected = []
        address = "2607:fb91:88a3:1234::b" // a new cellular session
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertFalse(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)))
    }

    /// Only looking at the Android choice leaves the record of the other code alone: an iPad that
    /// scanned that one is still saved on the name.
    func testLookingAtTheAndroidCodeKeepsTheIPhonesNameForTheOthers() throws {
        names = FakeHostName()
        ipv6Only = true
        makeSession()
        address = "2607:fb91:88a2:e822::a"
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        _ = session.wireGuardConfig(for: ready)
        _ = session.androidConfig(for: ready)
        _ = session.wireGuardConfig(for: ready)
        server.connected = [ready.address]
        server.endpoints = [ready.address: "[2607:fb91:88a2:e822::99]:51820"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [name()])
    }

    /// Android's code is there where the others aren't: with the hotspot off on an IPv6-only carrier
    /// and no name to give. It has 172.20.10.1 while the name is refused too, and a new code after a
    /// device connects or the window runs out has the new key.
    func testAndroidsCodeNeedsNeitherTheNameNorAnAddressForTheOthers() throws {
        ipv6Only = true // no mDNS: no name
        makeSession()
        session.openAddWindow()
        let first = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNil(session.wireGuardConfig(for: first))
        XCTAssertTrue(session.androidConfig(for: first).contains("Endpoint = \(hotspot):51820\n"))
        address = hotspot
        session.syncWithHotspot()
        server.connected = [first.address]
        server.endpoints = [first.address: "172.20.10.4:41234"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot])

        let next = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNotEqual(next.privateKey, first.privateKey)
        XCTAssertTrue(session.androidConfig(for: next).contains(next.privateKey.base64EncodedString()))
        session.closeAddWindow()
        now += 11 * 60
        session.syncWithHotspot() // the watcher's round ends the window
        session.openAddWindow()
        let later = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNotEqual(later.privateKey, next.privateKey)
        XCTAssertTrue(session.androidConfig(for: later).contains(later.privateKey.base64EncodedString()))

        let refused = FakeHostName()
        refused.refuses = "taken by another device on the hotspot"
        names = refused
        address = "2607:fb91:88a2:e822::a"
        makeSession()
        session.syncWithHotspot()
        session.openAddWindow()
        let third = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: third)).contains("Endpoint = [2607:fb91:88a2:e822::a]:51820\n"), "the name fails")
        XCTAssertTrue(session.androidConfig(for: third).contains("Endpoint = \(hotspot):51820\n"))
    }

    /// Give it a new config works with Android's code too: the device keeps its place and is saved on
    /// 172.20.10.1.
    func testAReplacementFromTheAndroidCodeIsSavedOn172() throws {
        names = FakeHostName()
        ipv6Only = true
        var saved = WireGuardSetup.new()
        let phone = try XCTUnwrap(saved.addPeer(name: "Pixel", host: "2001:db8::1"))
        makeSession(saved: saved)
        address = "2607:fb91:88a2:e822::a"
        session.syncWithHotspot()
        session.openAddWindow(replacing: phone.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        _ = session.androidConfig(for: ready)
        server.connected = [ready.address]
        server.endpoints = [ready.address: "172.20.10.4:41234"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.id), [phone.id])
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot])
    }

    /// A device that connects with a code this launch never showed is saved on the address it reached:
    /// with no record of where the code pointed, a guess of the name would leave a device on the address
    /// unflagged once the address changes. A device that has the name is told it needs a new config
    /// only until it connects again.
    func testADeviceFromACodeNeverShownIsSavedOnTheAddressItReached() throws {
        names = FakeHostName()
        ipv6Only = true
        makeSession()
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady) // no wireGuardConfig(for:): nothing shown
        server.connected = [ready.address]
        server.endpoints = [ready.address: "[2607:fb91:88a2:e822::99]:51820"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [a])
        server.connected = []
        address = b
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertTrue(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)), "its config may have a")
        server.connected = [ready.address]
        server.endpoints = [ready.address: "[2607:fb91:88a3:1234::99]:51820"]
        session.sampleTraffic()
        server.connected = []
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [b])
        XCTAssertFalse(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)), "it connected, so it reaches b")
    }

    /// A named code whose handshake comes over IPv4 (a Windows PC, which takes IPv4 there) is saved on
    /// 172.20.10.1, which never changes, not on the name.
    func testANamedCodeReachedOverIPv4IsSavedOn172() throws {
        names = FakeHostName()
        ipv6Only = true
        makeSession()
        address = "2607:fb91:88a2:e822::a"
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = \(name()):51820\n"))
        server.connected = [ready.address]
        server.endpoints = [ready.address: "172.20.10.5:51820"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot])
    }

    /// Where the sheet's code pointed is kept by its key: the next code, never shown, gets no name from
    /// the one before it, so its device is saved on the address it reached.
    func testTheNextCodeDoesntTakeTheLastOnesName() throws {
        names = FakeHostName()
        ipv6Only = true
        makeSession()
        let a = "2607:fb91:88a2:e822::a"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        let first = try XCTUnwrap(session.wireGuardReady)
        _ = session.wireGuardConfig(for: first)
        server.connected = [first.address]
        server.endpoints = [first.address: "[2607:fb91:88a2:e822::98]:51820"]
        session.sampleTraffic()
        let next = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNotEqual(next.publicKey, first.publicKey)
        server.connected = [first.address, next.address]
        server.endpoints[next.address] = "[2607:fb91:88a2:e822::99]:51820"
        session.sampleTraffic()
        let hosts = Dictionary(uniqueKeysWithValues: session.wireGuardPeers.map { ($0.address, $0.host) })
        XCTAssertEqual(hosts[first.address], name())
        XCTAssertEqual(hosts[next.address], a)
    }

    /// A code the sheet showed with the address and then with the name may have been scanned either
    /// way, so the device is saved on the address it reached, and is told to add itself again once
    /// that changes rather than never.
    func testADeviceFromACodeShownWithTheAddressTooIsSavedOnTheAddress() throws {
        let host = FakeHostName()
        host.refuses = "taken by another device on the hotspot"
        names = host
        makeSession()
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = [\(a)]:51820\n"), "the name fails")
        host.refuses = nil
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = \(name()):51820\n"), "answered again")
        _ = session.androidConfig(for: ready) // doesn't clear it
        server.connected = [ready.address]
        server.endpoints = [ready.address: "[2607:fb91:88a2:e822::99]:51820"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [a])
        server.connected = []
        address = b
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertTrue(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)))
    }

    /// Where a connected device reached Tether is an address, never the name: while the hotspot has
    /// only 172.20.10.1 on an IPv6-only carrier, a device whose handshake isn't known yet is saved
    /// there, not on a name its config may not have.
    func testWhereADeviceReachedTetherIsNeverTheName() throws {
        names = FakeHostName()
        ipv6Only = true
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        address = hotspot // the IPv6 address isn't there yet
        session.syncWithHotspot()
        server.connected = [ipad.address] // no endpoint read yet
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot])
    }

    /// Answering the name with mDNS can make iOS ask for Local Network access, so it waits for
    /// Continue on the screen before that question. WireGuard starts on the hotspot all the same.
    func testTheNameWaitsForTheLocalNetworkScreen() {
        names = FakeHostName()
        introduced = false
        makeSession()
        let a = "2607:fb91:88a2:e822::a"
        address = a
        session.syncWithHotspot()
        XCTAssertTrue(server.running, "WireGuard is not held back")
        XCTAssertEqual(names?.changes, [], "no mDNS before Continue")

        introduced = true
        session.syncWithHotspot()
        XCTAssertEqual(names?.changes, ["\(name()) \(a)"], "the next round answers the name")
    }

    /// Over IPv4 every config points at 172.20.10.1, though the name is answered there too. On an IPv6-only
    /// hotspot a computer with IPv4 (a Windows PC) gets 172.20.10.1 from the page too.
    func testOverIPv4ConfigsKeep172_20_10_1() throws {
        names = FakeHostName()
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = 172.20.10.1:51820\n"))
        let config = body(page.ask(.config(), from: "172.20.10.2"))
        XCTAssertTrue(config.contains("Endpoint = 172.20.10.1:51820\n"))
        XCTAssertFalse(config.contains("# Where .local"), config)
        XCTAssertEqual(names?.changes, ["\(name()) 172.20.10.1"])

        address = "2607:fb91:88a2:e822::a"
        session.syncWithHotspot()
        let v4 = body(page.ask(.config(), from: "172.20.10.3"))
        XCTAssertTrue(v4.contains("Endpoint = 172.20.10.1:51820\n"), v4)
        XCTAssertFalse(v4.contains("# Where .local"), v4)
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [hotspot, hotspot])
    }

    /// The name comes from the server's key, which is in the Keychain, so a relaunch, or a reinstall
    /// that drops the app's other data, keeps it, and with it every config made for it.
    func testTheNameStaysTheSameAcrossLaunches() throws {
        names = FakeHostName()
        makeSession()
        let a = "2607:fb91:88a2:e822::a"
        address = a
        session.syncWithHotspot()
        let first = try XCTUnwrap(names?.published)
        XCTAssertNotNil(first.name.range(of: #"^tether-[0-9a-f]{4}\.local$"#, options: .regularExpression), first.name)

        let relaunched = FakeHostName()
        let again = HotspotSession(devices: WireGuardDevices(secrets: secrets), server: FakeServer(), keepAlive: FakeSound(),
                                   page: FakePage(), sceneActive: true, hotspotAddress: { [unowned self] in address },
                                   carrierIPv6Only: { true }, hostName: relaunched)
        again.syncWithHotspot()
        XCTAssertEqual(relaunched.published, first)
    }

    /// A name mDNS refuses, taken by another device say, is never given: the QR code and the page
    /// have the address.
    func testARefusedNameIsNotGiven() throws {
        names = FakeHostName()
        names?.refuses = "taken by another device on the hotspot"
        makeSession()
        let a = "2607:fb91:88a2:e822::a"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: try XCTUnwrap(session.wireGuardReady))).contains("Endpoint = [\(a)]:51820\n"))
        let config = body(page.ask(.config(), from: "2607:fb91:88a2:e822::99"))
        XCTAssertTrue(config.contains("Endpoint = [\(a)]:51820\n"), config)
        XCTAssertFalse(config.contains("# Where .local"), config)
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [a])
    }

    /// A device on the address, set up before every config named the iPhone, is still told to be added
    /// again once the address changes. One on the name, from the QR code, isn't, also once the carrier
    /// gives IPv4 again, where the name answers with 172.20.10.1. While an IPv6-only
    /// carrier's hotspot is back on 172.20.10.1 before its IPv6 address, it waits.
    func testADeviceOnTheAddressIsToldToAddItAgainAndOneOnTheNameIsNot() throws {
        names = FakeHostName()
        ipv6Only = true
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        var saved = WireGuardSetup.new()
        _ = saved.addPeer(name: "Old iPad", host: a)
        makeSession(saved: saved)
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNotNil(session.wireGuardConfig(for: scanned))
        server.connected = [scanned.address]
        server.endpoints = [scanned.address: "[2607:fb91:88a2:e822::98]:51820"]
        session.sampleTraffic()
        server.connected = []
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [a, name()])
        let (onAddress, onName) = (session.wireGuardPeers[0], session.wireGuardPeers[1])
        let rounds: [(address: String?, ipv6Only: Bool, onAddress: Bool, onName: Bool, line: UInt)] = [
            (a, true, false, false, #line),
            (b, true, true, false, #line),
            (hotspot, true, true, false, #line), // the IPv6 address isn't there yet
            (hotspot, false, true, false, #line), // IPv4 from the carrier again: the name answers with 172.20.10.1
            (b, true, true, false, #line),
        ]
        for round in rounds {
            address = round.address
            ipv6Only = round.ipv6Only
            session.syncWithHotspot()
            XCTAssertEqual(session.newConfig(onAddress), round.onAddress ? .oldAddress : nil, line: round.line)
            XCTAssertEqual(session.newConfig(onName), round.onName ? .nameNotAnswered : nil, line: round.line)
        }
    }

    /// A device on the name can't connect while mDNS can't answer it: taken by another device, or
    /// refused (Local Network off, say). It says so, and a new config, from the page or the code, has
    /// the address, not the same name again. Still being checked, it waits.
    func testADeviceOnANameThatIsntAnsweredIsToldToAddItAgain() throws {
        names = FakeHostName()
        makeSession()
        address = "2607:fb91:88a2:e822::a"
        session.syncWithHotspot()
        session.openAddWindow()
        _ = page.ask(.config(), from: "2607:fb91:88a2:e822::99")
        let peer = try XCTUnwrap(session.wireGuardPeers.first)
        XCTAssertEqual(peer.host, name())
        XCTAssertNil(session.newConfig(peer))
        names?.confirms = false
        XCTAssertNil(session.newConfig(peer), "still being checked")
        names?.refuses = "taken by another device on the hotspot"
        XCTAssertEqual(session.newConfig(peer), .nameNotAnswered, "its own words, not an old address")
        XCTAssertTrue(session.needsNewConfig(peer))
        XCTAssertTrue(body(page.ask(.config(), from: "2607:fb91:88a2:e822::98")).contains("Endpoint = [2607:fb91:88a2:e822::a]:51820\n"))
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: try XCTUnwrap(session.wireGuardReady))).contains("Endpoint = [2607:fb91:88a2:e822::a]:51820\n"))
        names?.refuses = nil
        names?.confirms = true
        XCTAssertFalse(session.needsNewConfig(peer), "answered again")
    }

    /// mDNS failing or answering again changes what a device on the name says, with no other change on
    /// the screen, so the screen is told then too.
    func testTheScreenFollowsTheNameFailingAndAnsweringAgain() throws {
        names = FakeHostName()
        makeSession()
        address = "2607:fb91:88a2:e822::a"
        session.syncWithHotspot()
        var changes = 0
        session.willChange = { changes += 1 }
        names?.refuses = "taken by another device on the hotspot"
        XCTAssertEqual(changes, 1, "failed")
        names?.refuses = nil
        XCTAssertEqual(changes, 2, "answered again")
    }

    /// The QR code names the iPhone on an IPv6 hotspot, and the device that connects with it is saved
    /// on the name, so a new address doesn't ask for a new config.
    func testADeviceFromAQRCodeOnAnIPv6HotspotIsSavedOnTheName() throws {
        names = FakeHostName()
        makeSession()
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = \(name()):51820\n"))
        server.connected = [ready.address]
        server.endpoints = [ready.address: "[2607:fb91:88a2:e822::99]:51820"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [name()])
        server.connected = []
        address = b
        session.syncWithHotspot()
        XCTAssertFalse(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)))
    }

    /// Without mDNS the QR code keeps the address, and so does the saved device.
    func testWithoutMDNSTheQRCodeKeepsTheAddress() throws {
        makeSession()
        let a = "2607:fb91:88a2:e822::a"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = [\(a)]:51820\n"))
        server.connected = [ready.address]
        server.endpoints = [ready.address: "[2607:fb91:88a2:e822::99]:51820"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [a])
    }

    /// The code names the iPhone while mDNS is still checking the name, so the sheet doesn't show one
    /// code with the address and then another with the name, and the device stays on the name.
    func testTheCodeNamesTheIPhoneBeforeTheNameIsConfirmed() throws {
        let host = FakeHostName()
        host.confirms = false
        names = host
        makeSession()
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = \(name()):51820\n"), "not answered yet")
        host.confirms = true
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = \(name()):51820\n"), "drawn again")
        server.connected = [ready.address]
        server.endpoints = [ready.address: "[2607:fb91:88a2:e822::99]:51820"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [name()])
        server.connected = []
        address = b
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertFalse(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)))
    }

    /// A new config for a device on an old IPv6 address names the iPhone, and the device keeps its id,
    /// name and limit, now on the name.
    func testANewConfigOnAnIPv6HotspotMovesTheDeviceToTheName() throws {
        names = FakeHostName()
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad", host: "2607:fb91:1111:2222::1"))
        saved.limitPeer(ipad.id, 10_000_000_000)
        makeSession(saved: saved)
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        XCTAssertTrue(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)), "on an old address")
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(try XCTUnwrap(session.wireGuardConfig(for: ready)).contains("Endpoint = \(name()):51820\n"))
        server.connected = [ready.address]
        server.endpoints = [ready.address: "[2607:fb91:88a2:e822::99]:51820"]
        session.sampleTraffic()
        let peer = try XCTUnwrap(session.wireGuardPeers.first)
        XCTAssertEqual(session.wireGuardPeers.count, 1, "not a second device")
        XCTAssertEqual(peer.id, ipad.id)
        XCTAssertEqual(peer.name, "iPad")
        XCTAssertEqual(peer.limit, 10_000_000_000)
        XCTAssertEqual(peer.host, name())
        XCTAssertNil(session.replacing)
        server.connected = []
        address = b
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertFalse(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)), "the name follows")
    }

    /// A device on the name that connects over IPv6 keeps the name: its config has it, not the address
    /// the handshake came to. Overwritten, it would be told to add itself again at the next address.
    func testAConnectedDeviceOnTheNameKeepsIt() throws {
        names = FakeHostName()
        makeSession()
        let a = "2607:fb91:88a2:e822::a", b = "2607:fb91:88a3:1234::b"
        address = a
        session.syncWithHotspot()
        session.openAddWindow()
        _ = page.ask(.config(), from: "2607:fb91:88a2:e822::99")
        let peer = try XCTUnwrap(session.wireGuardPeers.first)
        server.connected = [peer.address]
        server.endpoints = [peer.address: "[2607:fb91:88a2:e822::99]:51820"]
        session.sampleTraffic()
        session.leftScreen()
        session.watch()
        XCTAssertEqual(session.wireGuardPeers.map(\.host), [name()])
        server.connected = []
        address = b
        session.syncWithHotspot()
        XCTAssertFalse(session.needsNewConfig(try XCTUnwrap(session.wireGuardPeers.first)))
    }

    // MARK: Problems

    /// One watcher round: the hotspot, the Keychain and the server as they are, then what shows.
    private struct Round {
        var address: String?
        var locked = false
        var startFails = false
        var problem: WireGuardProblem?
        var serverRunning: Bool
        var line: UInt = #line
    }

    private func run(_ rounds: [Round]) {
        makeSession(locked: rounds.first?.locked ?? false)
        for round in rounds {
            address = round.address
            secrets.failing = round.locked
            server.startError = round.startFails ? FakeServer.Failure() : nil
            session.syncWithHotspot()
            XCTAssertEqual(session.wireGuardProblem, round.problem, line: round.line)
            XCTAssertEqual(server.running, round.serverRunning, line: round.line)
            XCTAssertEqual(session.sharing, round.address != nil && round.problem == nil, line: round.line)
        }
    }

    func testLockedKeysThenUnlocked() {
        run([
            Round(address: nil, locked: true, problem: locked, serverRunning: false), // from launch, hotspot or not
            Round(address: hotspot, locked: true, problem: locked, serverRunning: false),
            Round(address: hotspot, problem: nil, serverRunning: true),
        ])
        XCTAssertEqual(server.starts, [hotspot], "nothing is tried while the keys are locked")
        XCTAssertNotNil(session.wireGuardReady, "the QR code appears once the keys load")
    }

    func testAStartThatFailsIsTriedAgainEachRound() {
        run([
            Round(address: hotspot, startFails: true, problem: couldntStart, serverRunning: false),
            Round(address: hotspot, startFails: true, problem: couldntStart, serverRunning: false),
            Round(address: hotspot, problem: nil, serverRunning: true),
        ])
        XCTAssertEqual(server.starts, [hotspot, hotspot, hotspot])
    }

    func testAStartErrorGoesWithTheHotspot() {
        run([
            Round(address: hotspot, startFails: true, problem: couldntStart, serverRunning: false),
            Round(address: nil, startFails: true, problem: nil, serverRunning: false),
            Round(address: hotspot, problem: nil, serverRunning: true),
        ])
    }

    /// Another socket on the port is something the person can act on, so it's said (the issue in the shared log).
    func testAPortInUseSaysSo() {
        struct InUse: Error, CustomStringConvertible {
            var description: String { "listen udp 172.20.10.1:51820: bind: address already in use" }
        }
        makeSession()
        address = hotspot
        server.startError = InUse()
        session.syncWithHotspot()
        XCTAssertEqual(session.wireGuardProblem, HotspotSession.problem(starting: InUse()))
        XCTAssertEqual(session.wireGuardProblem, .portTaken)
        server.startError = nil
        session.syncWithHotspot()
        XCTAssertNil(session.wireGuardProblem, "gone once it starts")
    }

    /// Each problem is a title that names the reason, a line on what to do, and a button where there's
    /// one (M9), so the status card says it once.
    func testEachProblemSaysItsReasonOnce() {
        struct Locked: Error {}
        XCTAssertEqual(HotspotSession.problem(with: Locked()), .keysLocked)
        XCTAssertEqual(HotspotSession.problem(with: WireGuardDevices.Unreadable()), .keysUnreadable)
        XCTAssertEqual(HotspotSession.problem(with: WireGuardDevices.Unsaved(reason: Locked())), .keysUnsaved)
        XCTAssertEqual(HotspotSession.problem(starting: Locked()), .couldNotStart)

        let cases: [(WireGuardProblem, String, String, WireGuardProblem.Action?, UInt)] = [
            (.keysLocked, "Tether can't read its keys yet",
             "iOS opens them after the first unlock since a restart. Tether tries again by itself. If this stays for a minute, restart the iPhone.", nil, #line),
            (.keysUnreadable, "Tether can't read its saved keys", "Start over with new keys. Every device has to be added again.", .startOver, #line),
            (.keysUnsaved, "Tether can't save its keys", "It tries again by itself. If this stays, share the log in a GitHub issue.", .shareLog, #line),
            (.portTaken, "Port 51820 is taken",
             "Something else on this iPhone uses it. Turn off other VPN or WireGuard tunnels here, or restart the iPhone. Tether tries again by itself.", nil, #line),
            (.couldNotStart, "Tether couldn't start", "It tries again by itself. If this stays, share the log in a GitHub issue.", .shareLog, #line),
        ]
        for (problem, title, line, action, at) in cases {
            XCTAssertEqual(problem.title, title, line: at)
            XCTAssertEqual(problem.line, line, line: at)
            XCTAssertEqual(problem.action, action, line: at)
            XCTAssertEqual(problem.text, "\(title). \(line)", line: at)
        }
        XCTAssertEqual(WireGuardProblem.Action.startOver.title, "Start over with new keys")
        XCTAssertEqual(WireGuardProblem.Action.shareLog.title, "Share the log")
    }

    func testTheSetupProblemComesBeforeTheStartProblem() {
        run([
            Round(address: hotspot, locked: true, startFails: true, problem: locked, serverRunning: false),
            Round(address: hotspot, startFails: true, problem: couldntStart, serverRunning: false),
            Round(address: hotspot, problem: nil, serverRunning: true),
        ])
    }

    /// A shared log shows whether a recovery happened in the background or after Tether was opened (#231).
    func testComingOnScreenAndLeavingItAreLogged() {
        var logged: [String] = []
        makeSession(log: { logged.append($0) })
        session.leftScreen()
        session.cameOnScreen()
        XCTAssertEqual(logged.filter { $0.hasPrefix("Tether ") }, ["Tether left the screen", "Tether on screen"])
    }

    /// Whether the cellular data went with the hotspot, read only in the round it goes (#191).
    func testTheHotspotGoingAwaySaysWhatTheCellularDataHas() {
        var logged: [String] = []
        var reads = 0
        makeSession(cellular: { reads += 1; return "pdp_ip0: no address, data line: LTE" }, log: { logged.append($0) })
        address = hotspot
        session.syncWithHotspot()
        address = nil
        for _ in 0..<3 { session.syncWithHotspot() }
        XCTAssertEqual(logged.filter { $0.hasPrefix("hotspot address gone") },
                       ["hotspot address gone or changed, stopping (pdp_ip0: no address, data line: LTE)"])
        XCTAssertEqual(reads, 1)
    }

    /// With nothing to say about the cellular data, as in a demo, the line has no empty brackets.
    func testTheHotspotGoingAwayWithNoCellularText() {
        var logged: [String] = []
        makeSession(log: { logged.append($0) })
        address = hotspot
        session.syncWithHotspot()
        address = nil
        session.syncWithHotspot()
        XCTAssertEqual(logged.filter { $0.hasPrefix("hotspot address gone") }, ["hotspot address gone or changed, stopping"])
    }

    func testAProblemIsLoggedOnceNotEveryRound() {
        var logged: [String] = []
        makeSession(log: { logged.append($0) })
        address = hotspot
        server.startError = FakeServer.Failure()
        for _ in 0..<3 { session.syncWithHotspot() }
        XCTAssertEqual(logged.filter { $0.hasPrefix("WireGuard not started") }, ["WireGuard not started: port in use"])
    }

    /// The screen says the same for every reason, so a new reason is still logged (#190).
    func testADifferentReasonIsLoggedToo() {
        var logged: [String] = []
        makeSession(log: { logged.append($0) })
        address = hotspot
        server.startError = FakeServer.Failure()
        session.syncWithHotspot()
        server.startError = FakeServer.Refused()
        session.syncWithHotspot()
        session.syncWithHotspot()
        XCTAssertEqual(logged.filter { $0.hasPrefix("WireGuard not started") },
                       ["WireGuard not started: port in use", "WireGuard not started: the device list repeats a key or address"])
    }

    // MARK: Devices

    /// The server refuses a list by what's in it, so starting it again with the same list is refused
    /// too: it stays stopped and says why, rather than running without the change.
    func testADeviceListTheServerRefusesLeavesItStoppedUntilTheNextRound() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let peer = try XCTUnwrap(devices.connectReady())
        let other = try XCTUnwrap(devices.connectReady())
        server.refusedAddress = other.address
        session.removeWireGuardDevice(peer.id)
        XCTAssertEqual(server.starts, [hotspot, hotspot], "tried again with the saved devices")
        XCTAssertFalse(server.running, "a removed device is never let in")
        XCTAssertEqual(session.wireGuardProblem, couldntStart)
        server.refusedAddress = nil
        session.syncWithHotspot()
        XCTAssertTrue(server.running)
        XCTAssertFalse(server.lastSetup?.serverPeers.contains(peer) ?? true, "the removed device isn't let in")
        XCTAssertNil(session.wireGuardProblem)
    }

    /// A list the server refuses while the saved devices can't be read stops it: starting it again
    /// would need that setup, and leaving it running with the old list could let in what the new one
    /// keeps out (#333).
    func testARefusedListWithTheDevicesUnreadableStopsTheServer() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let peer = try XCTUnwrap(devices.connectReady())
        XCTAssertTrue(server.running)
        secrets.savesFail = true
        devices.reset()
        XCTAssertFalse(devices.loaded, "a reset that can't be saved leaves the devices unread")
        server.refusedAddress = peer.address
        session.dnsChanged()
        XCTAssertFalse(server.running, "stopped, not left with the list from before")
        XCTAssertEqual(server.starts, [hotspot], "not started again without the saved devices")
    }

    /// A retry of the next code that fails for another reason puts that reason in the log too (#190).
    func testEachReasonTheNextCodeCantBeSavedIsLogged() {
        var logged: [String] = []
        makeSession(log: { logged.append($0) })
        address = hotspot
        session.syncWithHotspot()
        secrets.savesFail = true
        session.openAddWindow()
        secrets.saveError = FlakySecrets.Full()
        session.syncWithHotspot()
        session.syncWithHotspot()
        XCTAssertEqual(logged.filter { $0.hasPrefix("WireGuard: the code for the next device can't be saved") },
                       ["WireGuard: the code for the next device can't be saved: Locked()",
                        "WireGuard: the code for the next device can't be saved: Full()"])
    }

    /// The problem says what failed and that Tether tries again, and leaves where to share the log
    /// to the screen that shows it, which has the button (#408). Gone once a later try saves one.
    func testTheNextCodesProblemSaysWhatFailed() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        secrets.savesFail = true
        session.openAddWindow()
        XCTAssertEqual(session.wireGuardReadyProblem, "The code for the next device can't be saved. Tether tries again by itself.")
        secrets.savesFail = false
        session.syncWithHotspot()
        XCTAssertNil(session.wireGuardReadyProblem)
    }

    func testARenameThatCantBeSavedSaysSoUntilAChangeSaves() throws {
        makeSession()
        let peer = try XCTUnwrap(devices.connectReady())
        let other = try XCTUnwrap(devices.connectReady())
        secrets.savesFail = true
        session.renameWireGuardDevice(peer.id, to: "Kitchen iPad")
        XCTAssertEqual(session.wireGuardPeers.first?.name, peer.name, "the old name stays")
        XCTAssertEqual(session.wireGuardDeviceProblem,
                       HotspotSession.DeviceProblem(device: peer.id, text: "The new name couldn't be saved."))
        secrets.savesFail = false
        XCTAssertTrue(session.removeWireGuardDevice(other.id))
        XCTAssertNil(session.wireGuardDeviceProblem, "any change that saves clears it")
    }

    func testARemovalThatCantBeSavedSaysSoUntilAChangeSaves() throws {
        makeSession()
        let peer = try XCTUnwrap(devices.connectReady())
        secrets.savesFail = true
        XCTAssertFalse(session.removeWireGuardDevice(peer.id))
        XCTAssertEqual(session.wireGuardPeers.map(\.id), [peer.id], "the device stays")
        XCTAssertEqual(session.wireGuardDeviceProblem,
                       HotspotSession.DeviceProblem(device: peer.id, text: "The device couldn't be removed."))
        secrets.savesFail = false
        session.renameWireGuardDevice(peer.id, to: "Kitchen iPad")
        XCTAssertNil(session.wireGuardDeviceProblem)
        XCTAssertEqual(session.wireGuardPeers.first?.name, "Kitchen iPad")
    }

    func testABackgroundRoundClaimsTheReadyDevice() throws {
        makeSession()
        address = hotspot
        session.openAddWindow()
        session.leftScreen() // the sheet still open, the 10 minutes run from here
        session.watch()
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        session.watch()
        XCTAssertEqual(session.wireGuardPeers.map(\.address), [ready.address])
        XCTAssertNotNil(session.wireGuardReady)
        XCTAssertNotEqual(session.wireGuardReady?.address, ready.address, "a new code for the next device")
        XCTAssertEqual(server.lastSetup?.serverPeers.count, 2, "the server lets in the device and the new code")
    }

    func testOnScreenTheSamplerClaimsAndTheWatcherDoesnt() throws {
        makeSession(sceneActive: true)
        address = hotspot
        session.watch()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        session.watch()
        XCTAssertTrue(session.wireGuardPeers.isEmpty)
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.address), [ready.address])
        XCTAssertEqual(session.wireGuardConnected, [ready.address])
    }

    func testTheShortcutReadsWhoIsConnectedNow() {
        makeSession(sceneActive: false)
        address = hotspot
        session.syncWithHotspot()
        server.connected = ["10.7.0.2", "10.7.0.3"]
        XCTAssertEqual(session.shortcutState(), ShortcutReply.State(running: true, connected: 2, problem: nil))
        sound.silent = true // iOS gave the keep-alive no sound
        XCTAssertFalse(session.shortcutState().sharing)
    }

    /// The notifications need who is connected in the background too, where the sampler doesn't run.
    func testABackgroundRoundReadsWhoIsConnected() {
        makeSession(sceneActive: false)
        address = hotspot
        session.watch()
        server.connected = ["10.7.0.2"]
        XCTAssertEqual(session.connectedNow, [], "the last round's read, not a new one")
        session.watch()
        XCTAssertEqual(session.connectedNow, ["10.7.0.2"])
        XCTAssertEqual(session.wireGuardConnected, [], "the screen's list waits for the sampler")
        address = nil
        session.watch()
        XCTAssertEqual(session.connectedNow, [], "nobody once the hotspot goes")
    }

    func testOnScreenWhoIsConnectedIsTheSamplers() {
        makeSession(sceneActive: true)
        address = hotspot
        session.watch()
        server.connected = ["10.7.0.2"]
        session.watch()
        XCTAssertEqual(session.connectedNow, [])
        session.sampleTraffic()
        XCTAssertEqual(session.connectedNow, ["10.7.0.2"])
    }

    /// Back on screen, the list starts from the last background read, not from before the app left,
    /// until the sampler's next read.
    func testComingBackOnScreenStartsFromTheLastBackgroundRead() {
        makeSession(sceneActive: false)
        address = hotspot
        server.connected = ["10.7.0.2"]
        session.watch()
        session.cameOnScreen()
        XCTAssertEqual(session.wireGuardConnected, ["10.7.0.2"])
        XCTAssertEqual(session.connectedNow, ["10.7.0.2"])
    }

    /// Until the first background round reads again, the screen's last list stands, not one from an earlier time away.
    func testLeavingTheScreenKeepsTheSamplersList() {
        makeSession(sceneActive: false)
        address = hotspot
        server.connected = ["10.7.0.3"]
        session.watch()
        session.cameOnScreen()
        server.connected = ["10.7.0.2"]
        session.sampleTraffic()
        session.leftScreen()
        XCTAssertEqual(session.connectedNow, ["10.7.0.2"])
    }

    // MARK: The config page

    func testThePageListensWhereTheServerDoes() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(page.starts, ["\(hotspot):80"])
        session.syncWithHotspot()
        XCTAssertEqual(page.starts.count, 1, "no restart while it runs")
        address = "172.20.10.3"
        session.syncWithHotspot()
        XCTAssertEqual(page.starts, ["\(hotspot):80", "172.20.10.3:80"], "a new address, a new page")
        address = nil
        session.syncWithHotspot()
        XCTAssertFalse(page.running)
    }

    /// Each failure is logged once, until the page listens again.
    func testAPageThatListensAgainLogsItsNextFailure() {
        var logged: [String] = []
        makeSession(log: { logged.append($0) })
        address = hotspot
        session.syncWithHotspot()
        page.fail()
        session.syncWithHotspot()
        page.fail()
        XCTAssertEqual(logged.filter { $0 == "config page: address in use" }.count, 1, "the same failure again")
        session.syncWithHotspot()
        page.becomeReady()
        page.fail()
        XCTAssertEqual(logged.filter { $0 == "config page: address in use" }.count, 2, "\(logged)")
    }

    func testAPageThatFailsIsStartedAgainNextRound() {
        var logged: [String] = []
        makeSession(log: { logged.append($0) })
        address = hotspot
        session.syncWithHotspot()
        page.becomeReady()
        page.fail()
        XCTAssertTrue(logged.contains("config page: address in use"), "\(logged)")
        XCTAssertTrue(server.running, "WireGuard goes on without it")
        XCTAssertNil(session.wireGuardProblem)
        session.syncWithHotspot()
        XCTAssertEqual(page.starts.count, 2)
    }

    func testNoPageWithoutTheServer() {
        makeSession(locked: true)
        address = hotspot
        session.syncWithHotspot()
        XCTAssertTrue(page.starts.isEmpty, "the keys are locked")
        secrets.failing = false
        server.startError = FakeServer.Failure()
        session.syncWithHotspot()
        XCTAssertTrue(page.starts.isEmpty, "the server didn't start")
        server.startError = nil
        session.syncWithHotspot()
        XCTAssertEqual(page.starts, ["\(hotspot):80"])
    }

    // MARK: The page through the tunnel (#27)

    /// The devices reach the iPhone's own addresses only for the config page, and only where its
    /// listener is ready: each address as it gets ready, not all once one is.
    func testThePageOpensThroughTheTunnelWhereItListens() {
        makeSession()
        let v6 = "2607:fb91:88a2:e822::a"
        address = v6
        session.syncWithHotspot()
        XCTAssertEqual(server.page, [], "not before a listener is ready")
        page.becomeReady([hotspot])
        XCTAssertEqual(server.page, [hotspot])
        page.becomeReady([hotspot, v6])
        XCTAssertEqual(server.page, [hotspot, v6])
    }

    /// Add a device shows the PAC's address only where the page listens (#346), and redraws when that
    /// changes: each address as its listener gets ready, none once the page fails.
    func testTheSessionSaysWhereThePageIsReadyAndRedraws() {
        makeSession()
        let v6 = "2607:fb91:88a2:e822::a"
        address = v6
        session.syncWithHotspot()
        var changes = 0
        session.willChange = { changes += 1 }
        XCTAssertEqual(session.pageReadyHosts, [], "started, not ready")
        page.becomeReady([hotspot])
        XCTAssertEqual(session.pageReadyHosts, [hotspot])
        XCTAssertEqual(changes, 1, "a redraw, so the sheet shows it")
        page.becomeReady([hotspot, v6])
        XCTAssertEqual(session.pageReadyHosts, [hotspot, v6])
        XCTAssertEqual(changes, 2)
        page.fail()
        XCTAssertEqual(session.pageReadyHosts, [])
    }

    /// Another app has port 80: Tether's page fails, WireGuard goes on, and the devices must not
    /// reach that app through the tunnel. Not on the next round's try either.
    func testAPageThatFailsStaysClosedThroughTheTunnel() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        page.fail()
        XCTAssertTrue(server.running)
        XCTAssertEqual(server.page, [])
        session.syncWithHotspot()
        page.fail()
        XCTAssertEqual(page.starts.count, 2)
        XCTAssertEqual(server.page, [])
        session.syncWithHotspot()
        page.becomeReady()
        page.fail()
        XCTAssertEqual(server.page, [], "it listened, then failed")
    }

    func testAPageThatStopsClosesThroughTheTunnel() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        page.becomeReady()
        XCTAssertEqual(server.page, [hotspot])
        page.stop()
        XCTAssertTrue(server.running)
        XCTAssertEqual(server.page, [])
    }

    /// A new WireGuard server opens the page nowhere, so it's opened again once the page listens again.
    func testARestartedServerOpensThePageAgain() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        page.becomeReady()
        server.stop() // as if it went away. The next round starts it again
        session.syncWithHotspot()
        XCTAssertEqual(server.starts.count, 2)
        XCTAssertEqual(server.page, [], "not before the page listens again")
        page.becomeReady()
        XCTAssertEqual(server.page, [hotspot])
    }

    private var tunnels: Set<String> = []

    private func body(_ response: ConfigPage.Response) -> String { String(decoding: response.body, as: UTF8.self) }

    // MARK: The config page's connection check (#524)

    /// A run, made the way a device makes one: the button on the page, then the page it opens.
    private func checkRun(file: StaticString = #filePath, line: UInt = #line) throws -> String {
        func value(_ start: String, in text: String) throws -> String {
            let after = try XCTUnwrap(text.components(separatedBy: start).dropFirst().first, text, file: file, line: line)
            return String(after.prefix { $0 != "\"" })
        }
        let code = try value("href=\"/check?c=", in: body(page.ask(.page)))
        return try value("data-run=\"", in: body(page.ask(.check(code: code))))
    }

    private func checkSays(_ response: ConfigPage.Response, _ key: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        let all = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]
        guard let value = key.split(separator: ".").reduce(all as Any?, { ($0 as? [String: Any])?[String($1)] }) else { return "none" }
        if let flag = value as? Bool { return flag ? "yes" : "no" }
        return "\(value)"
    }

    func testTheChecksStartAsksTheServerOnceAndReadsItsResult() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let run = try checkRun()
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run)), "phone.state"), "idle")
        XCTAssertEqual(server.checkStarts, 0)
        XCTAssertEqual(checkSays(page.ask(.checkStart(run: run)), "phone.state"), "running")
        XCTAssertEqual(checkSays(page.ask(.checkStart(run: run)), "phone.state"), "running")
        XCTAssertEqual(server.checkStarts, 1)
        server.check = ServerCheck(id: 1, state: .done, internet: true, names: false)
        let said = page.ask(.checkState(run: run))
        XCTAssertEqual(["phone.state", "phone.internet", "phone.names", "keptOut", "vpn"].map { checkSays(said, $0) },
                       ["done", "yes", "no", "none", "no"])
    }

    /// A DNS server picked in Settings reaches the server once Settings closes. Until then a check
    /// asks the one from before, and what it found must not pass for the new one's.
    func testACheckWhileSettingsIsOpenIsTheOldDNSServers() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let run = try checkRun()
        dns = .servers(["9.9.9.9"])
        XCTAssertEqual(checkSays(page.ask(.checkStart(run: run)), "phone.state"), "running")
        server.check = ServerCheck(id: 1, state: .done, internet: true, names: true)
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run)), "phone.state"), "done", "the server hasn't changed")
        session.dnsChanged()
        XCTAssertEqual(server.lastDNS, .servers(["9.9.9.9"]))
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run)), "phone.state"), "cancelled")
    }

    /// The VPN is read for the request itself: the page decides by it whether to load anything.
    func testNoCheckRunsWithoutTheVPNItsToGoThrough() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let run = try checkRun()
        onlyThroughVPN = true // and no round since
        XCTAssertEqual(checkSays(page.ask(.checkStart(run: run)), "keptOut"), "vpn")
        XCTAssertEqual(server.checkStarts, 0)
        vpn = "utun4"
        let said = page.ask(.checkState(run: run))
        XCTAssertEqual(checkSays(said, "keptOut"), "none")
        XCTAssertEqual(checkSays(said, "vpn"), "yes")
    }

    /// The server knows nothing of Only share through a VPN, so a running check is ended before
    /// the devices are paused for it, and it couldn't try its next address outside the VPN.
    func testTheCheckIsCancelledBeforeEveryonesPausedForTheVPN() throws {
        onlyThroughVPN = true
        vpn = "utun4"
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let run = try checkRun()
        XCTAssertEqual(checkSays(page.ask(.checkStart(run: run)), "phone.state"), "running")
        let cancelled = server.setupsAtCancel.count
        vpn = nil
        session.checkVPN()
        let before = try XCTUnwrap(server.setupsAtCancel.dropFirst(cancelled).first ?? nil, "not cancelled")
        XCTAssertNil(before.ready?.paused, "cancelled before the pause went to the server")
        XCTAssertNotNil(server.lastSetup?.ready?.paused)
        XCTAssertEqual(server.check?.state, .cancelled)
        vpn = "utun4"
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run)), "phone.state"), "cancelled")
    }

    /// The switch turned on with a VPN already on ends what was open before, the check too.
    func testTurningOnOnlyThroughAVPNCancelsTheCheck() throws {
        vpn = "utun4"
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.checkVPN()
        let run = try checkRun()
        _ = page.ask(.checkStart(run: run))
        let cancelled = server.setupsAtCancel.count
        onlyThroughVPN = true
        session.checkVPN()
        XCTAssertGreaterThan(server.setupsAtCancel.count, cancelled)
        XCTAssertEqual(server.check?.state, .cancelled)
    }

    /// With no device yet the server's list is the same paused or not, and the check still ends.
    func testWithNoDeviceTheCheckIsCancelledWhenTheVPNGoes() throws {
        onlyThroughVPN = true
        vpn = "utun4"
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let run = try checkRun()
        XCTAssertEqual(checkSays(page.ask(.checkStart(run: run)), "phone.state"), "running")
        vpn = nil
        session.checkVPN()
        XCTAssertEqual(server.check?.state, .cancelled)
    }

    func testTheTotalLimitCancelsTheCheckAndStartsNone() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        // Room for a gigabyte more than what's counted already.
        XCTAssertTrue(session.setTotalLimit(session.totalUsage.thisMonth.total + 1_000_000_000))
        let run = try checkRun()
        XCTAssertEqual(checkSays(page.ask(.checkStart(run: run)), "phone.state"), "running")
        server.totals = TrafficTotals(bytesUp: 0, bytesDown: 5_000_000_000)
        session.sampleTraffic()
        XCTAssertTrue(session.totalBlocked)
        XCTAssertEqual(server.check?.state, .cancelled)
        let next = try checkRun()
        XCTAssertEqual(checkSays(page.ask(.checkStart(run: next)), "keptOut"), "total")
        XCTAssertEqual(server.checkStarts, 1)
    }

    /// A VPN that carries only some of the internet doesn't count for Only share through a VPN, and
    /// can still be the way to Cloudflare, so the page hears of it (#524).
    func testTheCheckSaysAVPNThatDoesntCountIsOnToo() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let run = try checkRun()
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run)), "vpn"), "no")
        tunnels = ["1.1.1.1 utun4 10.2.0.2"]
        onlyFamily = .ipv4
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run)), "vpn"), "yes")
    }

    /// A VPN that doesn't count changes which way the iPhone's check goes too: one starting, going
    /// or taking another's place ends a running check, and an earlier result isn't shared.
    func testAVPNThatDoesntCountStartingStoppingOrChangingEndsTheCheck() throws {
        for (before, after) in [([], ["utun4 10.2.0.2"]), (["utun4 10.2.0.2"], []), (["utun4 10.2.0.2"], ["utun5 10.9.0.2"])] as [(Set<String>, Set<String>)] {
            makeSession()
            address = hotspot
            session.syncWithHotspot()
            tunnels = before
            let run = try checkRun()
            XCTAssertEqual(checkSays(page.ask(.checkStart(run: run)), "phone.state"), "running")
            tunnels = after
            XCTAssertEqual(checkSays(page.ask(.checkState(run: run)), "phone.state"), "cancelled", "\(before) to \(after)")
            // A finished one, then: another run soon after doesn't take it.
            server.check = ServerCheck(id: server.checkStarts, state: .done, internet: true, names: true)
            tunnels = before
            now += ConnectionChecks.startEvery
            let second = try checkRun()
            XCTAssertEqual(checkSays(page.ask(.checkStart(run: second)), "phone.state"), "running")
            server.check = ServerCheck(id: server.checkStarts, state: .done, internet: true, names: true)
            XCTAssertEqual(checkSays(page.ask(.checkState(run: second)), "phone.state"), "done")
            tunnels = after
            let third = try checkRun()
            XCTAssertEqual(checkSays(page.ask(.checkStart(run: third)), "phone.state"), "idle", "\(before) to \(after)")
        }
    }

    /// One device's limit pauses only that device: the iPhone's check is everyone's and goes on.
    func testADeviceAtItsOwnLimitLeavesTheCheckRunning() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        _ = page.ask(.config(), from: "172.20.10.2")
        let device = try XCTUnwrap(session.wireGuardPeers.first)
        server.connected = [device.address]
        server.endpoints = [device.address: "172.20.10.2:51820"]
        XCTAssertTrue(session.setLimit(device.id, session.usage(of: device.id).thisMonth.total + 1_000_000_000))
        let run = try checkRun()
        XCTAssertEqual(checkSays(page.ask(.checkStart(run: run)), "phone.state"), "running")
        let cancels = server.setupsAtCancel.count
        server.peerTraffic = [device.address: TrafficTotals(bytesUp: 0, bytesDown: 5_000_000_000)]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.first?.paused, .atLimit)
        XCTAssertEqual(server.setupsAtCancel.count, cancels)
        server.check = ServerCheck(id: 1, state: .done, internet: true, names: true)
        let said = page.ask(.checkState(run: run), from: "172.20.10.2")
        XCTAssertEqual(["phone.state", "paused", "keptOut"].map { checkSays(said, $0) }, ["done", "yes", "none"])
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run), from: "172.20.10.9"), "paused"), "no")
    }

    /// A new config for a paused device, taken while the check runs: the run goes on, and the device
    /// is still paused once its new tunnel connects.
    func testReplacingAPausedDeviceLeavesTheCheckRunning() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        _ = page.ask(.config(), from: "172.20.10.2")
        session.closeAddWindow()
        let device = try XCTUnwrap(session.wireGuardPeers.first)
        session.pauseWireGuardDevice(device.id)
        let run = try checkRun()
        XCTAssertEqual(checkSays(page.ask(.checkStart(run: run)), "phone.state"), "running")
        let cancels = server.setupsAtCancel.count
        session.openAddWindow(replacing: device.id)
        XCTAssertEqual(page.ask(.config(), from: "172.20.10.2").status, .ok)
        let replaced = try XCTUnwrap(session.wireGuardPeers.first)
        XCTAssertEqual(session.wireGuardPeers.map(\.id), [device.id])
        XCTAssertNotEqual(replaced.address, device.address)
        XCTAssertNotNil(replaced.paused)
        XCTAssertEqual(server.setupsAtCancel.count, cancels)
        XCTAssertEqual(server.checkStarts, 1)
        server.check = ServerCheck(id: 1, state: .done, internet: true, names: true)
        // Nothing has come from the new tunnel yet, so nothing says where that device is.
        let before = page.ask(.checkState(run: run), from: "172.20.10.2")
        XCTAssertEqual(["phone.state", "paused"].map { checkSays(before, $0) }, ["done", "no"])
        server.connected = [replaced.address]
        server.endpoints = [replaced.address: "172.20.10.2:51821"]
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run), from: "172.20.10.2"), "paused"), "yes")
    }

    /// A paused device's new config, connected but not claimed yet, still sends keepalives: that
    /// doesn't make it one that gets through.
    func testAPausedDevicesUnclaimedNewConfigIsPausedToTheCheck() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        saved.pausePeer(ipad.id, .byYou)
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        // No round has claimed it yet.
        server.connected = [ready.address]
        server.endpoints = [ready.address: "172.20.10.2:51821"]
        server.received = [ready.address: 100]
        let run = try checkRun()
        _ = page.ask(.checkState(run: run), from: "172.20.10.2")
        now = now.addingTimeInterval(10)
        server.received[ready.address] = 132
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run), from: "172.20.10.2"), "paused"), "yes")
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.2")).contains("This device isn't connected to Tether."))
        session.resumeWireGuardDevice(ipad.id)
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run), from: "172.20.10.2"), "paused"), "no")
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.2")).contains("This device is connected to Tether."))
    }

    /// A paused device is told so by where its tunnel connects from, which the page's requests come
    /// from too.
    func testTheCheckTellsAPausedDeviceByItsAddress() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        _ = page.ask(.config(), from: "172.20.10.2")
        let device = try XCTUnwrap(session.wireGuardPeers.first)
        server.connected = [device.address]
        server.endpoints = [device.address: "172.20.10.2:51820"]
        let run = try checkRun()
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run)), "paused"), "no")
        session.pauseWireGuardDevice(device.id)
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run)), "paused"), "yes")
        XCTAssertEqual(checkSays(page.ask(.checkState(run: run), from: "172.20.10.9"), "paused"), "no")
    }

    /// The code in a page's download link, new with each page. Nil for a page without one.
    private func linkCode(_ response: ConfigPage.Response) -> String? {
        let html = body(response)
        guard let start = html.range(of: "href=\"\(ConfigPage.configPath)?")?.upperBound else { return nil }
        let query = html[start...].prefix { $0 != "\"" }.replacingOccurrences(of: "&amp;", with: "&")
        return ConfigPage.Request(Data("GET \(ConfigPage.configPath)?\(query) HTTP/1.1\r\n\r\n".utf8), hosts: []).nonce
    }

    /// The code in the connection check's button.
    private func checkCode(_ response: ConfigPage.Response) -> String? {
        body(response).components(separatedBy: "href=\"/check?c=").dropFirst().first.map { String($0.prefix { $0 != "\"" }) }
    }

    /// The download link of the page a browser on `client` gets now.
    private func link(from client: String = "172.20.10.2") -> ConfigPage.Request {
        .config(nonce: linkCode(page.ask(.page, from: client)))
    }

    private func privateKey(_ response: ConfigPage.Response) -> Substring? {
        body(response).split(separator: "\n").first { $0.hasPrefix("PrivateKey = ") }
    }

    /// A download is a device added: it's listed, and the next one gets a new key, so two devices never share one.
    func testOnScreenADownloadAddsTheDevice() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        XCTAssertTrue(body(page.ask(.page)).contains("href=\"/Tether.conf?t=\(ConfigPage.token)&amp;n="))
        let ready = try XCTUnwrap(session.wireGuardReady)
        let first = page.ask(.config())
        XCTAssertEqual(first.status, .ok)
        XCTAssertEqual(body(first), session.wireGuardConfig(for: ready))
        XCTAssertTrue(first.extraHeaders.contains("Content-Disposition: attachment; filename=\"Tether-Device.conf\""))
        XCTAssertEqual(session.wireGuardPeers.map(\.address), [ready.address])
        XCTAssertEqual(session.wireGuardPeers.map(\.name), ["Device"])
        let next = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNotEqual(next.address, ready.address, "a new key for the next device")
        XCTAssertEqual(server.lastSetup?.serverPeers.map(\.address), [ready.address, next.address], "both let in")
        let second = page.ask(.config(), from: "172.20.10.3")
        XCTAssertEqual(body(second), session.wireGuardConfig(for: next))
        XCTAssertNotEqual(body(second), body(first))
        XCTAssertTrue(second.extraHeaders.contains("Content-Disposition: attachment; filename=\"Tether-Device-2.conf\""))
    }

    func testTheDownloadedDeviceConnectingAddsNothingMore() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        _ = page.ask(.config())
        let next = session.wireGuardReady
        server.connected = [ready.address]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.count, 1)
        XCTAssertEqual(session.wireGuardReady, next)
        XCTAssertEqual(session.wireGuardConnected, [ready.address])
    }

    /// The same as the QR code, which can only be seen while Tether is on screen.
    func testOffScreenThePageGivesNothing() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        session.leftScreen()
        let ready = session.wireGuardReady
        XCTAssertTrue(body(page.ask(.page)).contains("Open Tether on the iPhone"))
        let config = page.ask(.config())
        XCTAssertEqual(config.status, .notFound)
        XCTAssertFalse(body(config).contains("PrivateKey"))
        XCTAssertTrue(session.wireGuardPeers.isEmpty)
        XCTAssertEqual(session.wireGuardReady, ready)
        session.cameOnScreen()
        XCTAssertEqual(page.ask(.config()).status, .ok)
    }

    /// The PAC (#346) is answered while sharing, with Add a device closed and Tether in the background:
    /// a Mac or a Windows PC set to it fetches it again by itself at each network change. It follows
    /// the local networks setting at each request, and names the proxy whether it's on, off or paused:
    /// off, nothing listens there and the device goes direct, and a file the browser keeps is right
    /// once it's on. A pause stops the proxy's own traffic, but a device that goes direct then keeps
    /// using the hotspot, which the pause doesn't stop.
    func testThePageServesThePACInTheBackgroundWhateverTheProxysSwitch() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.leftScreen()
        session.syncWithHotspot()
        XCTAssertTrue(page.running, "the page listens in the background")
        let named = ConfigPage.pac(proxy: hotspot, own: [hotspot])
        XCTAssertEqual(page.ask(.pac), named, "off: it still names the proxy, with DIRECT after it")
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertEqual(page.ask(.pac), named)
        XCTAssertEqual(page.ask(.pacHead), named.forHead)
        blockLocal = false
        XCTAssertEqual(page.ask(.pac), ConfigPage.pac(proxy: hotspot, localNetworks: true, own: [hotspot]))
        session.pauseWireGuardDevice(try XCTUnwrap(session.proxy?.id))
        XCTAssertEqual(page.ask(.pac), ConfigPage.pac(proxy: hotspot, localNetworks: true, own: [hotspot]), "paused")
        XCTAssertTrue(session.wireGuardPeers.isEmpty, "nothing added")
        XCTAssertTrue(session.setProxy(on: false))
        XCTAssertEqual(page.ask(.pac), ConfigPage.pac(proxy: hotspot, localNetworks: true, own: [hotspot]))
    }

    /// With Only share through a VPN on and no VPN, the devices are kept out, the proxy included, and
    /// the PAC still names it: a device set to it goes direct when the proxy doesn't answer, which is
    /// the hotspot's own traffic, not Tether's.
    func testThePACNamesTheProxyWhileTheVPNSwitchKeepsDevicesOut() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        XCTAssertTrue(session.setProxy(on: true))
        onlyThroughVPN = true
        session.checkVPN()
        XCTAssertTrue(session.blockedWithoutVPN)
        XCTAssertEqual(page.ask(.pac), ConfigPage.pac(proxy: hotspot, own: [hotspot]))
        XCTAssertTrue(session.setProxy(on: false))
        XCTAssertEqual(page.ask(.pac), ConfigPage.pac(proxy: hotspot, own: [hotspot]), "off as well")
    }

    /// On an IPv6-only carrier a Mac fetches the PAC at the IPv6 address, and gets the proxy there. The
    /// iPhone's own addresses, both, go direct on either.
    func testOnAnIPv6HotspotThePACNamesTheProxyOfTheRequestsFamily() {
        ipv6Only = true
        makeSession()
        let v6 = "2607:fb91:88a2:e822:2c2a:d4de:6d26:71e2"
        address = v6
        session.syncWithHotspot()
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertEqual(page.ask(.pac, from: "2607:fb91:88a2:e822::5"), ConfigPage.pac(proxy: v6, own: [hotspot, v6]))
        XCTAssertEqual(page.ask(.pac, from: "172.20.10.3"), ConfigPage.pac(proxy: hotspot, own: [hotspot, v6]), "a Windows PC there takes IPv4")
    }

    func testADownloadThatCantBeSavedGivesNothing() {
        var logged: [String] = []
        makeSession(log: { logged.append($0) })
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = session.wireGuardReady
        secrets.savesFail = true
        let config = page.ask(.config())
        XCTAssertEqual(config.status, .unavailable)
        XCTAssertFalse(body(config).contains("PrivateKey"), "a key that isn't saved could never connect")
        XCTAssertTrue(session.wireGuardPeers.isEmpty)
        XCTAssertEqual(session.wireGuardReady, ready)
        XCTAssertTrue(logged.contains("WireGuard: 172.20.10.2 asked for the config, but the new device couldn't be saved"), "\(logged)")
    }

    /// The page that says so has the connection check's button, whose code works once like any other.
    func testTheButtonAfterAFailedSaveOpensOneRun() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        secrets.savesFail = true
        let config = page.ask(.config())
        XCTAssertEqual(config.status, .unavailable)
        let code = try XCTUnwrap(body(config).components(separatedBy: "href=\"/check?c=").dropFirst().first).prefix { $0 != "\"" }
        XCTAssertTrue(body(page.ask(.check(code: String(code)))).contains("data-run="))
        XCTAssertFalse(body(page.ask(.check(code: String(code)))).contains("data-run="), "a second run for one button")
    }

    /// A browser or download manager that fetches the same link twice gets the same config, and only
    /// one device is listed.
    func testTheSameLinkFetchedAgainSoonGetsTheSameConfig() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let fetched = link(from: "172.20.10.2")
        XCTAssertNotNil(fetched.nonce)
        let first = page.ask(fetched, from: "172.20.10.2")
        now = now.addingTimeInterval(ConfigPageHandler.repeatWithin - 1)
        XCTAssertEqual(page.ask(.configHead(nonce: fetched.nonce), from: "172.20.10.2"), first.forHead)
        XCTAssertEqual(page.ask(fetched, from: "172.20.10.2"), first)
        XCTAssertEqual(session.wireGuardPeers.count, 1)
        let other = page.ask(link(from: "172.20.10.3"), from: "172.20.10.3")
        XCTAssertNotEqual(other.body, first.body, "another device gets its own")
        now = now.addingTimeInterval(ConfigPageHandler.repeatWithin + 1)
        XCTAssertNotEqual(page.ask(fetched, from: "172.20.10.2").body, first.body, "a few seconds later it's a new device")
        XCTAssertEqual(session.wireGuardPeers.count, 3)
    }

    /// Through the proxy or a tunnel every device asks from the iPhone's own address, like devices
    /// behind one router. Each page's link is its own, so two devices a second apart get a key each,
    /// and a HEAD with another link doesn't name the first one's file.
    func testTwoDevicesAskingFromOneAddressGetAKeyEach() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let mac = link(from: hotspot), laptop = link(from: hotspot)
        XCTAssertNotNil(mac.nonce)
        XCTAssertNotEqual(mac.nonce, laptop.nonce, "a new code with each page")
        let first = page.ask(mac, from: hotspot)
        XCTAssertEqual(first.status, .ok)
        XCTAssertNotEqual(link(from: hotspot).nonce, mac.nonce, "a page never shows the last download's code")
        now = now.addingTimeInterval(1)
        let head = page.ask(.configHead(nonce: laptop.nonce), from: hotspot)
        XCTAssertTrue(head.extraHeaders.contains("Content-Disposition: attachment; filename=\"\(WireGuardSetup.fileName(for: ""))\""), "\(head.extraHeaders)")
        let second = page.ask(laptop, from: hotspot)
        XCTAssertEqual(second.status, .ok)
        XCTAssertNotEqual(try XCTUnwrap(privateKey(second)), try XCTUnwrap(privateKey(first)))
        XCTAssertEqual(session.wireGuardPeers.count, 2)
        XCTAssertNotEqual(page.ask(.config(), from: hotspot).body, second.body, "a download without a code is never a repeat")
        XCTAssertEqual(session.wireGuardPeers.count, 3)
    }

    func testARemovedDevicesConfigIsntHandedOutAgain() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        // The same link, so only the removal keeps it from being a repeat.
        let first = page.ask(.config(nonce: "a"))
        session.removeWireGuardDevice(try XCTUnwrap(session.wireGuardPeers.first).id)
        XCTAssertNotEqual(page.ask(.config(nonce: "a")).body, first.body)
    }

    func testAHeadAddsNoDevice() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = session.wireGuardReady
        let head = page.ask(.configHead())
        XCTAssertEqual(head.status, .ok)
        XCTAssertTrue(head.headOnly)
        let pageHead = page.ask(.pageHead)
        XCTAssertEqual(pageHead, ConfigPage.page(.ready, tunnel: .notConnected, nonce: linkCode(pageHead), check: checkCode(pageHead)).forHead)
        XCTAssertTrue(session.wireGuardPeers.isEmpty)
        XCTAssertEqual(session.wireGuardReady, ready)
        session.leftScreen()
        XCTAssertEqual(page.ask(.configHead()).status, .notFound)
    }

    func testAPageThatFailsEveryRoundIsLoggedOnce() {
        var logged: [String] = []
        makeSession(log: { logged.append($0) })
        address = hotspot
        session.syncWithHotspot()
        for _ in 0..<3 {
            page.fail()
            session.syncWithHotspot()
        }
        XCTAssertEqual(logged.filter { $0.hasPrefix("config page:") }, ["config page: address in use"])
        XCTAssertEqual(page.starts.count, 4, "still tried each round")
    }

    func testOtherRequestsGetTheirErrors() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(page.ask(.notFound), ConfigPage.notFound)
        XCTAssertEqual(page.ask(.notGet), ConfigPage.notGet)
        XCTAssertEqual(page.ask(.malformed), ConfigPage.malformed)
        XCTAssertTrue(session.wireGuardPeers.isEmpty)
    }

    // MARK: The add window

    /// The keys the server lets in now.
    private var letIn: [Data] { server.lastSetup?.serverPeers.map(\.publicKey) ?? [] }

    /// A photo of the QR code, or a .conf from days ago, connects only while Add a device is open (#29).
    func testAtLaunchTheCodeIsntLetIn() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertEqual(server.lastSetup?.serverPeers, [], "the devices only, and there are none yet")
        server.connected = [ready.address] // an old read, say: it can't have connected
        session.sampleTraffic()
        XCTAssertTrue(session.wireGuardPeers.isEmpty, "not listed")
        XCTAssertEqual(session.wireGuardReady, ready)
    }

    /// Each time Add a device opens after the window closed there's a new code, so a code from an
    /// earlier time never works again, after a relaunch too. It's saved before it's let in.
    func testOpeningAddADeviceLetsInANewCode() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let before = try XCTUnwrap(session.wireGuardReady)
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNotEqual(ready.publicKey, before.publicKey)
        XCTAssertEqual(server.lastSetup?.serverPeers, [ready.peer])
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.ready, ready, "saved")
    }

    func testTheCodeWorksTenMinutesAfterTheSheetClosesThenGoes() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        now = minutes(5)
        session.closeAddWindow()
        now = minutes(14.9)
        session.syncWithHotspot()
        XCTAssertEqual(letIn, [ready.publicKey])
        now = minutes(15)
        session.syncWithHotspot()
        XCTAssertEqual(letIn, [], "off the server")
        session.openAddWindow()
        let next = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNotEqual(next.publicKey, ready.publicKey, "a new code replaces it")
        XCTAssertEqual(letIn, [next.publicKey])
    }

    /// The sampler checks too, every second on screen.
    func testOnScreenTheSamplerClosesTheWindow() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        session.closeAddWindow()
        now = minutes(10)
        session.sampleTraffic()
        XCTAssertEqual(letIn, [])
    }

    /// A device that scanned the code and isn't connected yet still can when the sheet opens again.
    func testReopeningWithinTheTenMinutesKeepsTheCode() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        session.closeAddWindow()
        now = minutes(9)
        session.openAddWindow()
        XCTAssertEqual(session.wireGuardReady, ready)
        XCTAssertEqual(letIn, [ready.publicKey])
    }

    /// A sheet left open in the background isn't on screen: the 10 minutes run from leaving it.
    func testLeavingTheScreenWithTheSheetOpenStartsTheTenMinutes() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        now = minutes(1)
        session.leftScreen()
        now = minutes(10.9)
        session.watch()
        XCTAssertEqual(letIn, [ready.publicKey])
        now = minutes(11)
        session.watch()
        XCTAssertEqual(letIn, [], "off the server")
        session.cameOnScreen() // the sheet still open
        let next = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNotEqual(next.publicKey, ready.publicKey)
        XCTAssertEqual(letIn, [next.publicKey])
    }

    func testThePageHandsOutTheConfigOnlyWhileTheWindowIsOpen() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let first = page.ask(.page)
        XCTAssertEqual(first, ConfigPage.page(.openAddDevice, tunnel: .notConnected, check: checkCode(first)))
        let closed = page.ask(.config())
        XCTAssertEqual(closed.status, .notFound)
        XCTAssertFalse(body(closed).contains("PrivateKey"))
        XCTAssertTrue(session.wireGuardPeers.isEmpty)
        session.openAddWindow()
        let ready = page.ask(.page)
        XCTAssertEqual(ready, ConfigPage.page(.ready, tunnel: .notConnected, nonce: linkCode(ready), check: checkCode(ready)))
        session.closeAddWindow()
        now = minutes(9.9)
        XCTAssertEqual(page.ask(.config(), from: "172.20.10.3").status, .ok)
        now = minutes(10)
        let late = page.ask(.config(), from: "172.20.10.4")
        XCTAssertEqual(late.status, .notFound, "by the clock, before the watcher's next round")
        XCTAssertFalse(body(late).contains("PrivateKey"))
        XCTAssertEqual(session.wireGuardPeers.count, 1)
    }

    func testAClaimedDeviceKeepsWorkingAfterTheWindowCloses() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.id), [ready.id])
        session.closeAddWindow()
        now = minutes(10)
        session.syncWithHotspot()
        XCTAssertEqual(letIn, [ready.publicKey], "the device, not the next code")
    }

    /// A device whose first handshake came after the last read, in the background where reads are
    /// 15 seconds apart, is listed as the window closes, not locked out.
    func testADeviceThatConnectedJustBeforeTheWindowClosesIsListed() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        session.leftScreen()
        session.watch()
        now = minutes(9.9)
        server.connected = [ready.address]
        server.handshakes = [ready.address: minutes(9.9)]
        now = minutes(10)
        session.watch()
        XCTAssertEqual(session.wireGuardPeers.map(\.id), [ready.id])
        XCTAssertEqual(letIn, [ready.publicKey], "the device, not the next code")
    }

    /// A handshake after the window ended, seen by the next round up to 20 s later, adds nothing: the
    /// code no longer works (#161).
    func testAHandshakeAfterTheWindowEndedIsntListed() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        session.leftScreen()
        session.watch()
        now = minutes(10.2)
        server.connected = [ready.address]
        server.handshakes = [ready.address: minutes(10.1)]
        session.watch()
        XCTAssertTrue(session.wireGuardPeers.isEmpty)
        XCTAssertFalse(letIn.contains(ready.publicKey), "its code no longer works")
    }

    /// Handshake times are whole seconds. A window that ends at .25 s and a handshake at .75 s of the
    /// same second read as the same time, and the device isn't added (#161).
    func testAHandshakeInTheWindowsLastSecondIsntListed() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        now = minutes(0).addingTimeInterval(0.25)
        session.leftScreen()
        session.watch()
        now = minutes(10.2)
        server.connected = [ready.address]
        server.handshakes = [ready.address: minutes(10)] // 0.75 s after the end, cut to the second
        session.watch()
        XCTAssertTrue(session.wireGuardPeers.isEmpty)
    }

    /// A new code that can't be saved leaves no code rather than the old one, and the old one stays
    /// off the server after a relaunch too, where the Keychain still has it.
    func testACodeThatCantBeReplacedIsntLetIn() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let old = try XCTUnwrap(session.wireGuardReady)
        secrets.savesFail = true
        session.openAddWindow()
        XCTAssertNil(session.wireGuardReady)
        XCTAssertNotNil(session.wireGuardReadyProblem)
        XCTAssertEqual(letIn, [])
        session.syncWithHotspot() // tries again
        XCTAssertEqual(letIn, [])
        XCTAssertEqual(page.ask(.config()).status, .notFound)

        let relaunched = FakeServer()
        let again = HotspotSession(devices: WireGuardDevices(secrets: secrets), server: relaunched, keepAlive: FakeSound(),
                                   page: FakePage(), sceneActive: true, hotspotAddress: { [unowned self] in address },
                                   now: { [unowned self] in now })
        again.syncWithHotspot()
        XCTAssertEqual(again.wireGuardReady, old, "still the saved one")
        XCTAssertEqual(relaunched.lastSetup?.serverPeers, [])
        again.openAddWindow()
        XCTAssertEqual(relaunched.lastSetup?.serverPeers, [])
        secrets.savesFail = false
        again.syncWithHotspot()
        let next = try XCTUnwrap(again.wireGuardReady)
        XCTAssertNotEqual(next.publicKey, old.publicKey)
        XCTAssertEqual(relaunched.lastSetup?.serverPeers, [next.peer], "a new one, once it's saved")
    }

    // MARK: The keep-alive sound

    /// One watcher round at `minute`: on screen or not, the hotspot, and whether the sound plays after it.
    private struct SoundRound {
        var minute: Double
        var onScreen: Bool
        var hotspot = false
        var wake = false
        /// A call, Siri or an alarm holds the audio.
        var call = false
        /// One came and went since the last round, with no round in between.
        var callEnded = false
        /// CallKit has a call on, while the sound plays again.
        var callOn = false
        var plays: Bool
        var line: UInt = #line
    }

    private func run(_ rounds: [SoundRound]) {
        makeSession(sceneActive: rounds.first?.onScreen ?? true)
        for round in rounds {
            now = minutes(round.minute)
            address = round.hotspot ? hotspot : nil
            session.sceneActive = round.onScreen
            sound.interrupted = round.call
            sound.interruptedSinceTaken = round.callEnded
            session.callOn = { round.callOn }
            if round.wake { session.wake(byYou: true) } else { session.syncWithHotspot() }
            XCTAssertEqual(sound.playing, round.plays, line: round.line)
        }
    }

    func testOnScreenTheSoundNeverStops() {
        run([
            SoundRound(minute: 0, onScreen: true, plays: true),
            SoundRound(minute: 30, onScreen: true, plays: true),
            // The 10 minutes run from the last round on screen.
            SoundRound(minute: 35, onScreen: false, plays: true),
            SoundRound(minute: 39.9, onScreen: false, plays: true),
            SoundRound(minute: 40, onScreen: false, plays: false),
        ])
    }

    func testABackgroundLaunchDoesntPlayUntilWoken() {
        run([
            SoundRound(minute: 0, onScreen: false, plays: false), // "Is Tether Sharing?" only reports
            SoundRound(minute: 1, onScreen: false, wake: true, plays: true), // Start Tether
            SoundRound(minute: 10.9, onScreen: false, plays: true),
            SoundRound(minute: 11, onScreen: false, plays: false),
            SoundRound(minute: 12, onScreen: false, wake: true, plays: true), // a stopped wait starts again
        ])
    }

    func testTheSoundPlaysTenMinutesAfterTheHotspotGoes() {
        run([
            SoundRound(minute: 0, onScreen: false, hotspot: true, plays: true), // a launch with the hotspot on
            SoundRound(minute: 60, onScreen: false, hotspot: true, plays: true),
            SoundRound(minute: 61, onScreen: false, plays: true),
            SoundRound(minute: 70.9, onScreen: false, plays: true),
            SoundRound(minute: 71, onScreen: false, plays: false),
            SoundRound(minute: 80, onScreen: false, hotspot: true, plays: true), // the hotspot back, a device joined
        ])
    }

    /// A call can take the hotspot away for as long as it lasts. The 10 minutes run from the call's
    /// end, so a long call doesn't leave Tether suspended, with its devices cut off until someone
    /// opens it (#191).
    func testTheTenMinutesRunFromTheEndOfACall() {
        run([
            SoundRound(minute: 0, onScreen: false, hotspot: true, plays: true),
            SoundRound(minute: 1, onScreen: false, call: true, plays: true), // the call takes the hotspot
            SoundRound(minute: 20, onScreen: false, call: true, plays: true),
            SoundRound(minute: 21, onScreen: false, plays: true), // the call is over, no device back yet
            SoundRound(minute: 29.9, onScreen: false, plays: true), // 10 minutes from the last round in the call
            SoundRound(minute: 30, onScreen: false, plays: false),
        ])
    }

    /// The sound plays again right after a call starts, so it no longer says a call is on. CallKit
    /// still does, and the 10 minutes run from the call's end all the same (#191).
    func testTheTenMinutesRunFromTheEndOfACallWithTheSoundBack() {
        run([
            SoundRound(minute: 0, onScreen: false, hotspot: true, plays: true),
            SoundRound(minute: 1, onScreen: false, callOn: true, plays: true), // the call takes the hotspot
            SoundRound(minute: 20, onScreen: false, callOn: true, plays: true),
            SoundRound(minute: 21, onScreen: false, plays: true), // the call is over, no device back yet
            SoundRound(minute: 29.9, onScreen: false, plays: true), // 10 minutes from the last round in the call
            SoundRound(minute: 30, onScreen: false, plays: false),
        ])
    }

    /// "Is Tether Sharing?" during a call only reports. The call keeps a sound that plays going, it
    /// doesn't start one.
    func testACallDoesntStartTheSoundOnABackgroundLaunch() {
        run([
            SoundRound(minute: 0, onScreen: false, callOn: true, plays: false),
            SoundRound(minute: 1, onScreen: false, callOn: true, plays: false),
        ])
    }

    /// A call that started and ended with no watcher round in between, while iOS held Tether back
    /// say, still counts: the 10 minutes run from the first round after it.
    func testACallBetweenTwoRoundsStillCounts() {
        run([
            SoundRound(minute: 0, onScreen: false, hotspot: true, plays: true),
            SoundRound(minute: 1, onScreen: false, plays: true), // the hotspot goes
            SoundRound(minute: 30, onScreen: false, callEnded: true, plays: true),
            SoundRound(minute: 39.9, onScreen: false, plays: true),
            SoundRound(minute: 40, onScreen: false, plays: false),
        ])
    }

    func testOpeningTetherStartsTheWaitAgain() {
        makeSession(sceneActive: false)
        session.syncWithHotspot()
        XCTAssertFalse(sound.playing, "a background launch only reports")
        now = minutes(1)
        session.cameOnScreen()
        XCTAssertTrue(sound.playing)
        now = minutes(2)
        session.leftScreen()
        session.syncWithHotspot()
        now = minutes(10.9)
        session.syncWithHotspot()
        XCTAssertTrue(sound.playing)
        now = minutes(11)
        session.syncWithHotspot()
        XCTAssertFalse(sound.playing, "10 minutes from the last round on screen")
    }

    func testWakeSaysWhetherTheSoundIsMade() {
        makeSession(sceneActive: false)
        XCTAssertTrue(session.wake(byYou: true))
        sound.silent = true // iOS refused the audio session, in the background say
        XCTAssertFalse(session.wake(byYou: true))
    }

    // MARK: Stopping when idle (#76)

    /// Start Tether in the background, with the hotspot on, then a watcher round.
    private func shareInTheBackground() {
        makeSession(sceneActive: false)
        address = hotspot
        session.wake(byYou: true)
        session.watch()
    }

    /// An idle stop takes the name down in the same round: iOS may suspend Tether before the next.
    func testAnIdleStopTakesTheNameDown() {
        names = FakeHostName()
        idleAfter = .tenMinutes
        makeSession(sceneActive: false)
        let a = "2607:fb91:88a2:e822::a"
        address = a
        session.wake(byYou: true)
        session.watch()
        XCTAssertEqual(names?.changes, ["\(name()) \(a)"])
        now = minutes(10)
        session.watch()
        XCTAssertFalse(server.running)
        XCTAssertEqual(names?.changes.last, "\(name()) -", "withdrawn with WireGuard")
    }

    func testSharingStopsAfterTheIdleTimeInTheBackground() {
        idleAfter = .tenMinutes
        shareInTheBackground()
        now = minutes(9.9)
        session.watch()
        XCTAssertTrue(session.sharing)
        now = minutes(10)
        session.watch()
        XCTAssertFalse(session.sharing)
        XCTAssertFalse(server.running)
        XCTAssertFalse(page.running)
        XCTAssertFalse(sound.playing, "so iOS suspends Tether and the battery is spared")
        XCTAssertEqual(session.idleStopped, IdleStopped(at: minutes(10), after: .tenMinutes))
        XCTAssertFalse(session.shortcutState().running, "Is Tether Sharing? says no")
        XCTAssertTrue(session.shortcutState().idleStopped, "and why")
        // The hotspot is still on, but it stays stopped.
        now = minutes(20)
        session.watch()
        XCTAssertFalse(server.running)
        XCTAssertFalse(sound.playing)
    }

    /// The log is for a bug report: English, whatever the screen's language.
    func testTheIdleStopIsLoggedInEnglish() throws {
        var logged: [String] = []
        idleAfter = .tenMinutes
        makeSession(sceneActive: false, log: { logged.append($0) })
        address = hotspot
        session.wake(byYou: true)
        session.watch()
        now = minutes(10)
        try withTranslation(["10 minutes": "10 Minuten"]) { session.watch() }
        XCTAssertTrue(logged.contains("no device connected for 10 minutes, stopping until Tether is opened"), "\(logged)")
    }

    /// Control Center or an alert over Tether makes it inactive, not backgrounded: it stays on
    /// screen, so the idle time doesn't run out (#364).
    func testIdleTimeInactiveButNotInTheBackgroundDoesNotStop() {
        idleAfter = .tenMinutes
        makeSession()
        address = hotspot
        session.watch()
        session.leftScreen()
        session.watch()
        now = minutes(10)
        session.watch()
        XCTAssertTrue(session.sharing, "still visible behind Control Center")
        XCTAssertNil(session.idleStopped)
    }

    // MARK: Stopping at low battery (#311)

    func testSharingStopsAtLowBatteryInTheBackground() {
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 25, charging: false)
        shareInTheBackground()
        XCTAssertTrue(session.sharing)
        battery.percent = 20
        now = minutes(1)
        session.watch()
        XCTAssertFalse(session.sharing)
        XCTAssertFalse(server.running)
        XCTAssertFalse(sound.playing, "so iOS suspends Tether")
        XCTAssertEqual(session.idleStopped, IdleStopped(at: minutes(1), after: .never, lowBattery: .twenty, batteryPercent: 20))
        XCTAssertTrue(session.shortcutState().lowBattery, "Is Tether Sharing? says why")
        now = minutes(2)
        session.watch()
        XCTAssertFalse(server.running, "it stays stopped")
    }

    /// On screen nothing stops, like the idle stop, but the main screen says it will.
    func testOnScreenItDoesNotStopButSaysItWill() {
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 15, charging: false)
        makeSession()
        address = hotspot
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertNil(session.idleStopped)
        XCTAssertEqual(session.belowBatteryStop, BelowBatteryStop(percent: 15, level: .twenty))
        battery.charging = true
        session.watch()
        XCTAssertNil(session.belowBatteryStop, "charging")
        battery.charging = false
        session.watch()
        session.leftScreen()
        session.enteredBackground()
        session.watch()
        XCTAssertFalse(session.sharing, "the first round in the background stops it")
    }

    /// Control Center or an alert over Tether makes it inactive, not backgrounded: it stays on
    /// screen, so nothing stops.
    func testInactiveButNotInTheBackgroundDoesNotStop() {
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 15, charging: false)
        makeSession()
        address = hotspot
        session.watch()
        session.leftScreen()
        now = minutes(1)
        session.watch()
        XCTAssertTrue(session.sharing, "still visible behind Control Center")
        XCTAssertNil(session.idleStopped)
        session.cameOnScreen()
        session.watch()
        XCTAssertTrue(session.sharing)
    }

    func testNoStopWhileChargingOrUnknown() {
        batteryLevel = .thirty
        battery = LowBatteryStop.Battery(percent: 5, charging: true)
        shareInTheBackground()
        now = minutes(1)
        session.watch()
        XCTAssertTrue(session.sharing, "charging or full")
        battery = .unknown
        session.watch()
        XCTAssertTrue(session.sharing, "iOS can't say")
    }

    /// Never, the default, doesn't turn battery monitoring on.
    func testNeverLeavesTheBatteryAlone() {
        battery = LowBatteryStop.Battery(percent: 1, charging: false)
        shareInTheBackground()
        now = minutes(1)
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertFalse(batteryMonitor.contains(true), "\(batteryMonitor)")
        XCTAssertFalse(session.startRefusedAtLowBattery)
    }

    func testOpeningTetherSharesAgainAfterALowBatteryStop() {
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 10, charging: false)
        shareInTheBackground()
        XCTAssertNotNil(session.idleStopped?.lowBattery)
        session.cameOnScreen()
        XCTAssertNil(session.idleStopped)
        XCTAssertTrue(session.sharing, "opening it shares, even below the level")
    }

    /// With Tether on screen nothing stops, so Start Tether isn't refused there.
    func testStartTetherIsNotRefusedOnScreen() {
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 10, charging: false)
        makeSession(sceneActive: true)
        XCTAssertFalse(session.startRefusedAtLowBattery)
    }

    /// Siri or Control Center over a visible, sharing Tether makes it inactive, not backgrounded:
    /// Start Tether isn't refused, since nothing would stop it.
    func testStartTetherIsNotRefusedWhileInactiveOnScreen() {
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 10, charging: false)
        makeSession(sceneActive: true)
        address = hotspot
        session.watch()
        session.leftScreen()
        XCTAssertFalse(session.startRefusedAtLowBattery)
        session.enteredBackground()
        XCTAssertTrue(session.startRefusedAtLowBattery, "in the background it is")
    }

    /// A launch straight into the background, by a Shortcut or a widget, already counts as the
    /// background: the first round below the level stops.
    func testABackgroundLaunchStopsOnTheFirstRound() {
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 15, charging: false)
        shareInTheBackground()
        XCTAssertFalse(session.sharing)
        XCTAssertEqual(session.idleStopped?.lowBattery, .twenty)
    }

    /// Coming back to the foreground ends the background before Tether is active again, so a round
    /// then doesn't stop.
    func testEnteringTheForegroundStopsNothing() {
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 25, charging: false)
        shareInTheBackground()
        battery.percent = 15
        session.enteringForeground()
        now = minutes(1)
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertNil(session.idleStopped)
    }

    /// Already sharing in the background when the battery drops between rounds: the refusal stops it
    /// now, not at the next round, so Start Tether's reply that sharing stopped is true.
    func testARefusedStartStopsASessionStillSharing() async {
        var refused: BelowBatteryStop?
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 25, charging: false)
        shareInTheBackground()
        XCTAssertTrue(session.sharing)
        battery.percent = 15
        refused = await session.refuseStartAtLowBattery(settle: {})
        XCTAssertEqual(refused, BelowBatteryStop(percent: 15, level: .twenty), "what it was refused for")
        XCTAssertFalse(session.sharing)
        XCTAssertFalse(server.running)
        XCTAssertFalse(sound.playing)
        XCTAssertEqual(session.idleStopped?.lowBattery, .twenty)
        battery.charging = true
        refused = await session.refuseStartAtLowBattery(settle: {})
        XCTAssertNil(refused, "charging, it isn't refused")
    }

    /// Start Tether would share and the next round stop again, so it doesn't start (#311).
    func testStartTetherIsRefusedBelowTheLevel() {
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 10, charging: false)
        makeSession(sceneActive: false)
        XCTAssertTrue(session.startRefusedAtLowBattery)
        battery.charging = true
        XCTAssertFalse(session.startRefusedAtLowBattery, "charging")
        battery = LowBatteryStop.Battery(percent: 30, charging: false)
        XCTAssertFalse(session.startRefusedAtLowBattery, "above the level")
    }

    func testOpeningTetherSharesAgain() {
        idleAfter = .tenMinutes
        shareInTheBackground()
        now = minutes(10)
        session.watch()
        session.cameOnScreen()
        XCTAssertNil(session.idleStopped)
        XCTAssertTrue(session.sharing)
        XCTAssertTrue(server.running)
        XCTAssertTrue(sound.playing)
    }

    // MARK: Stopping when unplugged (#362)

    /// Unplugging stops sharing in the background, whatever the percent, says it was unplugged, and
    /// keeps the note for Home.
    func testSharingStopsWhenUnpluggedInTheBackground() {
        batteryLevel = .unplugged
        battery = LowBatteryStop.Battery(percent: 100, charging: true)
        shareInTheBackground()
        XCTAssertTrue(session.sharing, "charging")
        battery.charging = false
        now = minutes(1)
        session.watch()
        XCTAssertFalse(session.sharing)
        XCTAssertFalse(server.running)
        XCTAssertFalse(sound.playing, "so iOS suspends Tether")
        XCTAssertEqual(session.idleStopped, IdleStopped(at: minutes(1), after: .never, lowBattery: .unplugged, batteryPercent: 100))
        XCTAssertEqual(session.lastStop, LastStop(at: minutes(1), reason: .unplugged))
        XCTAssertEqual(LastStop.load(from: noteDefaults), LastStop(at: minutes(1), reason: .unplugged))
        let state = session.shortcutState()
        XCTAssertTrue(state.lowBattery && state.unplugged, "Is Tether Sharing? says why")
    }

    /// On screen nothing stops, but the main screen says it will.
    func testUnpluggedOnScreenDoesNotStopButSaysItWill() {
        batteryLevel = .unplugged
        battery = LowBatteryStop.Battery(percent: 90, charging: false)
        makeSession()
        address = hotspot
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertEqual(session.belowBatteryStop, BelowBatteryStop(percent: 90, level: .unplugged))
        battery.charging = true
        session.watch()
        XCTAssertNil(session.belowBatteryStop, "charging")
    }

    /// The restart: a Shortcuts automation on When Charger Is Connected runs Start Tether. Unplugged
    /// it's refused, as it would stop again; on the charger it shares again.
    func testStartTetherSharesAgainOnceThePhoneIsPluggedIn() async {
        var refused: BelowBatteryStop?
        batteryLevel = .unplugged
        battery = LowBatteryStop.Battery(percent: 70, charging: false)
        shareInTheBackground()
        XCTAssertEqual(session.idleStopped?.lowBattery, .unplugged)
        refused = await session.refuseStartAtLowBattery(settle: {})
        XCTAssertEqual(refused, BelowBatteryStop(percent: 70, level: .unplugged))
        XCTAssertFalse(session.sharing)
        battery.charging = true
        now = minutes(3)
        refused = await session.refuseStartAtLowBattery(settle: {})
        XCTAssertNil(refused, "plugged in")
        XCTAssertTrue(session.wake(byYou: true), "the sound plays, so iOS keeps Tether running")
        XCTAssertTrue(session.sharing)
        XCTAssertTrue(server.running)
        XCTAssertNil(session.idleStopped)
        session.watch()
        XCTAssertTrue(session.sharing, "stays sharing on the charger")
    }

    /// iOS may have ended Tether since the stop: the automation launches it straight into the
    /// background, on the charger, and Start Tether shares.
    func testStartTetherOnTheChargerSharesAfterARelaunch() async {
        var refused: BelowBatteryStop?
        batteryLevel = .unplugged
        battery = LowBatteryStop.Battery(percent: 70, charging: true)
        makeSession(sceneActive: false)
        address = hotspot
        refused = await session.refuseStartAtLowBattery(settle: {})
        XCTAssertNil(refused)
        session.wake(byYou: true)
        session.watch()
        XCTAssertTrue(session.sharing)
    }

    /// Right after a relaunch iOS may not know the battery yet: Start Tether isn't refused and shares,
    /// and the first round that reads unplugged stops it.
    func testStartTetherWhileTheBatteryIsUnknownSharesUntilARoundReadsUnplugged() async {
        var refused: BelowBatteryStop?
        batteryLevel = .unplugged
        battery = .unknown
        makeSession(sceneActive: false)
        address = hotspot
        refused = await session.refuseStartAtLowBattery(settle: {})
        XCTAssertNil(refused)
        session.wake(byYou: true)
        session.watch()
        XCTAssertTrue(session.sharing, "unknown never stops")
        battery = LowBatteryStop.Battery(percent: 80, charging: false)
        now = minutes(1)
        session.watch()
        XCTAssertFalse(session.sharing)
        XCTAssertEqual(session.idleStopped?.lowBattery, .unplugged)
    }

    /// The log tells an unplugged stop and a refused Start Tether with the reading, so a device test
    /// can see a refusal on a stale reading.
    func testTheLogSaysUnpluggedAndWhyStartTetherWasRefused() async {
        var refused: BelowBatteryStop?
        var logged: [String] = []
        batteryLevel = .unplugged
        battery = LowBatteryStop.Battery(percent: 70, charging: false)
        makeSession(sceneActive: false, log: { logged.append($0) })
        address = hotspot
        session.wake(byYou: true)
        session.watch()
        XCTAssertTrue(logged.contains("iPhone unplugged at 70%, stopping until Tether is opened"), "\(logged)")
        refused = await session.refuseStartAtLowBattery(settle: {})
        XCTAssertNotNil(refused)
        XCTAssertEqual(logged.last, "Start Tether refused: iPhone unplugged at 70%")
        battery.percent = 15
        batteryLevel = .twenty
        refused = await session.refuseStartAtLowBattery(settle: {})
        XCTAssertNotNil(refused)
        XCTAssertEqual(logged.last, "Start Tether refused: battery at 15%, at or below 20%")
    }

    /// A charger automation can resume a suspended Tether before iOS tells it the charger is in, so
    /// the first reading still says unplugged. Start Tether reads again after a moment, and shares.
    func testStartTetherReadsAgainBeforeRefusingAndSharesOnceTheChargerShows() async {
        var logged: [String] = []
        batteryLevel = .unplugged
        battery = LowBatteryStop.Battery(percent: 70, charging: false)
        makeSession(sceneActive: false, log: { logged.append($0) })
        address = hotspot
        var waited = 0
        let refused = await session.refuseStartAtLowBattery(settle: { waited += 1; self.battery.charging = true })
        XCTAssertNil(refused)
        XCTAssertEqual(waited, 1)
        XCTAssertEqual(logged.last, "Start Tether: charging on a second reading")
        XCTAssertTrue(session.wake(byYou: true))
        session.watch()
        XCTAssertTrue(session.sharing)
    }

    /// Charging from the first reading: no wait.
    func testStartTetherOnTheChargerDoesNotWait() async {
        batteryLevel = .unplugged
        battery = LowBatteryStop.Battery(percent: 70, charging: true)
        makeSession(sceneActive: false)
        var waited = 0
        let refused = await session.refuseStartAtLowBattery(settle: { waited += 1 })
        XCTAssertNil(refused)
        XCTAssertEqual(waited, 0)
    }

    // MARK: Only share through a VPN

    /// With the switch on, no device gets through while no VPN carries the internet, and all do again
    /// as they were once one does. Nothing saved changes.
    func testOnlyThroughAVPNLetsNoDeviceThroughWithoutOne() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(server.lastSetup?.serverPeers.first { $0.id == ipad.id }?.paused, nil, "off: let through")

        onlyThroughVPN = true
        session.checkVPN()
        XCTAssertTrue(session.blockedWithoutVPN)
        XCTAssertNotNil(server.lastSetup?.serverPeers.first { $0.id == ipad.id }?.paused, "no VPN: kept out")
        XCTAssertNil(devices.setup.peers.first { $0.id == ipad.id }?.paused, "the saved device isn't paused")
        XCTAssertTrue(session.shortcutState().blockedWithoutVPN)
        server.connected = [ipad.address]
        session.sampleTraffic()
        XCTAssertEqual(session.connectedNow, [ipad.address], "kept out, but there, and through by itself once a VPN is on")

        vpn = "utun5"
        session.checkVPN()
        XCTAssertFalse(session.blockedWithoutVPN)
        XCTAssertEqual(session.vpnInterface, "utun5")
        XCTAssertNil(server.lastSetup?.serverPeers.first { $0.id == ipad.id }?.paused, "a VPN: let through again")
        session.sampleTraffic()
        XCTAssertEqual(session.connectedNow, [ipad.address])
    }

    /// Turning the switch on while a VPN is already on ends what the devices and the proxy have open:
    /// it may have opened before the VPN came up, and iOS keeps a connection where it opened. Pausing
    /// everything for a moment closes it, as a VPN that goes does, then all get through again.
    func testTurningTheSwitchOnEndsConnectionsOpenedBeforeTheVPN() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        XCTAssertTrue(session.setProxy(on: true))
        let before = server.setups.count
        vpn = "utun5"
        session.checkVPN()
        XCTAssertEqual(server.setups.count, before, "switch off: a VPN changes nothing")

        onlyThroughVPN = true
        session.checkVPN()
        XCTAssertFalse(session.blockedWithoutVPN)
        let changes = server.setups.dropFirst(before)
        XCTAssertEqual(changes.count, 2, "paused, then let through again")
        XCTAssertNotNil(changes.first?.serverPeers.first { $0.id == ipad.id }?.paused)
        XCTAssertNotNil(changes.first?.proxy?.paused)
        XCTAssertNil(server.lastSetup?.serverPeers.first { $0.id == ipad.id }?.paused)
        XCTAssertNil(server.lastSetup?.proxy?.paused)

        session.checkVPN()
        XCTAssertEqual(server.setups.count, before + 2, "only when it's turned on")
    }

    /// A start while there's no VPN starts with every device kept out, not let through for a round.
    func testAStartWithoutAVPNKeepsTheDevicesOutFromTheStart() throws {
        var saved = WireGuardSetup.new()
        _ = try XCTUnwrap(saved.addPeer(name: "iPad"))
        onlyThroughVPN = true
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        XCTAssertTrue(server.running)
        XCTAssertEqual(server.lastSetup?.serverPeers.allSatisfy { $0.paused != nil }, true)
    }

    /// A device added while there's no VPN connects, paused, and isn't taken for one whose config no
    /// longer works: the code's key stays on the server.
    func testTheCodeStillWorksWithoutAVPNButLetsNothingThrough() throws {
        onlyThroughVPN = true
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let ready = try XCTUnwrap(devices.setup.ready)
        let onServer = try XCTUnwrap(server.lastSetup?.serverPeers.first { $0.id == ready.peer.id }, "the code's key is let in")
        XCTAssertNotNil(onServer.paused, "but nothing gets through")
        XCTAssertNil(devices.setup.ready?.paused, "the saved code isn't paused")

        vpn = "utun5"
        session.checkVPN()
        XCTAssertNil(server.lastSetup?.serverPeers.first { $0.id == ready.peer.id }?.paused)
    }

    /// Devices kept out for want of a VPN are still there, so the idle stop waits for them, and they
    /// get through by themselves once a VPN is on.
    func testDevicesKeptOutWithoutAVPNHoldOffTheIdleStop() {
        idleAfter = .tenMinutes
        onlyThroughVPN = true
        shareInTheBackground()
        server.connected = ["10.7.0.2"]
        now = minutes(5)
        session.watch()
        now = minutes(30)
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertNil(session.idleStopped)
    }

    /// A device paused for a set time with its tunnel up comes back when the time is up (#312), so the
    /// idle stop waits for it as for a connected one. Paused until resumed, it doesn't.
    func testADevicePausedForATimeHoldsOffTheIdleStop() throws {
        idleAfter = .tenMinutes
        shareInTheBackground()
        let ipad = try XCTUnwrap(devices.connectReady())
        server.connected = [ipad.address]
        session.watch()
        session.pauseWireGuardDevice(ipad.id, for: .halfHour)
        for m in [5.0, 15, 29] {
            now = minutes(m)
            session.watch()
            XCTAssertTrue(session.sharing, "at \(m) minutes")
        }
        now = minutes(30)
        session.watch()
        XCTAssertNil(devices.setup.peers.first { $0.id == ipad.id }?.paused, "the time is up")
        XCTAssertTrue(session.sharing)
        XCTAssertTrue(server.running)

        session.pauseWireGuardDevice(ipad.id)
        now = minutes(40)
        session.watch()
        now = minutes(50)
        session.watch()
        XCTAssertFalse(session.sharing, "paused until resumed, it isn't coming back by itself")
    }

    /// The proxy paused for a set time comes back when the time is up too, so it holds off the idle
    /// stop until then, with only devices on the proxy and no tunnel up.
    func testTheProxyPausedForATimeHoldsOffTheIdleStop() throws {
        idleAfter = .tenMinutes
        shareInTheBackground()
        XCTAssertTrue(session.setProxy(on: true))
        let proxy = try XCTUnwrap(devices.setup.proxy?.id)
        session.pauseWireGuardDevice(proxy, for: .halfHour)
        for m in [5.0, 15, 29] {
            now = minutes(m)
            session.watch()
            XCTAssertTrue(session.sharing, "at \(m) minutes")
        }
        now = minutes(30)
        session.watch()
        XCTAssertNil(devices.setup.proxy?.paused, "the time is up")
        XCTAssertTrue(session.sharing)
        now = minutes(40)
        session.watch()
        XCTAssertFalse(session.sharing, "and then nothing holds it off")
    }

    /// A proxy turned off keeps its pause, but nobody waits for it: the idle stop goes on.
    func testAProxyTurnedOffHoldsNothingOff() throws {
        idleAfter = .tenMinutes
        shareInTheBackground()
        XCTAssertTrue(session.setProxy(on: true))
        let proxy = try XCTUnwrap(devices.setup.proxy?.id)
        session.pauseWireGuardDevice(proxy, for: .untilTomorrow)
        XCTAssertTrue(session.setProxy(on: false))
        XCTAssertNotNil(devices.setup.proxy?.paused?.until, "the pause is kept")
        now = minutes(5)
        session.watch()
        now = minutes(15)
        session.watch()
        XCTAssertFalse(session.sharing)
    }

    /// A timed pause past its end that couldn't be saved as ended holds nothing off, so it can't keep
    /// sharing on for ever. The device's and the proxy's.
    func testATimedPausePastItsEndHoldsNothingOff() throws {
        idleAfter = .tenMinutes
        shareInTheBackground()
        let ipad = try XCTUnwrap(devices.connectReady())
        server.connected = [ipad.address]
        XCTAssertTrue(session.setProxy(on: true))
        let proxy = try XCTUnwrap(devices.setup.proxy?.id)
        session.pauseWireGuardDevice(ipad.id, for: .halfHour)
        session.pauseWireGuardDevice(proxy, for: .halfHour)
        session.watch()
        secrets.savesFail = true
        for m in [30.0, 35, 45] {
            now = minutes(m)
            session.watch()
        }
        XCTAssertNotNil(devices.setup.peers.first { $0.id == ipad.id }?.paused?.until, "still saved as paused")
        XCTAssertFalse(session.sharing, "past its end it holds nothing off")
    }

    /// The hotspot goes in the round a timed pause ends: the stop's last count ends the pause, and the
    /// device it lets back in is on no server. Nobody is connected, after a round and after a Shortcut's
    /// look at the hotspot alone.
    func testATimedPauseEndingAsTheHotspotGoesConnectsNobody() throws {
        for shortcut in [false, true] {
            now = start
            shareInTheBackground()
            let ipad = try XCTUnwrap(devices.connectReady())
            server.connected = [ipad.address]
            session.pauseWireGuardDevice(ipad.id, for: .halfHour)
            session.watch()
            now = minutes(30)
            address = nil
            if shortcut { session.syncWithHotspot() } else { session.watch() }
            XCTAssertFalse(session.running)
            XCTAssertNil(devices.setup.peers.first { $0.id == ipad.id }?.paused, "the pause ended")
            XCTAssertEqual(session.connectedNow, [], shortcut ? "the Shortcut's look" : "a round")
            XCTAssertEqual(session.wireGuardConnected, [], shortcut ? "the Shortcut's look" : "a round")
        }
    }

    /// Sharing stopped because the hotspot went: nobody is connected, also once a resume publishes the list.
    func testAResumeAfterTheHotspotGoesConnectsNobody() throws {
        shareInTheBackground()
        let ipad = try XCTUnwrap(devices.connectReady())
        server.connected = [ipad.address]
        session.pauseWireGuardDevice(ipad.id)
        session.watch()
        address = nil
        session.syncWithHotspot()
        XCTAssertFalse(session.running)
        session.resumeWireGuardDevice(ipad.id)
        XCTAssertEqual(session.connectedNow, [])
        XCTAssertEqual(session.wireGuardConnected, [])
    }

    /// After a stop nobody is connected, also once a pause or a resume publishes the list again.
    func testAResumeAfterAStopConnectsNobody() throws {
        idleAfter = .tenMinutes
        shareInTheBackground()
        let ipad = try XCTUnwrap(devices.connectReady())
        server.connected = [ipad.address]
        session.pauseWireGuardDevice(ipad.id)
        session.watch()
        now = minutes(10)
        session.watch()
        XCTAssertFalse(session.sharing, "a device paused by you holds nothing off")
        session.resumeWireGuardDevice(ipad.id)
        XCTAssertEqual(session.connectedNow, [])
        XCTAssertEqual(session.wireGuardConnected, [])
    }

    /// A timed pause that ends in the round the idle time runs out: the device is back in that round,
    /// so nothing stops.
    func testATimedPauseEndingAtTheIdleDeadlineCountsInThatRound() throws {
        idleAfter = .thirtyMinutes
        shareInTheBackground()
        let ipad = try XCTUnwrap(devices.connectReady())
        session.pauseWireGuardDevice(ipad.id, for: .halfHour)
        now = minutes(1)
        session.watch() // no tunnel up, so the idle time starts
        now = minutes(31)
        server.connected = [ipad.address]
        session.watch()
        XCTAssertNil(devices.setup.peers.first { $0.id == ipad.id }?.paused)
        XCTAssertTrue(session.sharing)
        XCTAssertNil(session.idleStopped)
    }

    /// Over its limit when its time is up, a timed pause becomes paused at the limit in one save, not a
    /// resume and then a pause, where a second save that failed let the device through.
    func testATimedPauseOverItsLimitIsPausedAtTheLimitInOneSave() throws {
        shareInTheBackground()
        let ipad = try XCTUnwrap(devices.connectReady())
        server.connected = [ipad.address]
        XCTAssertTrue(session.setLimit(ipad.id, 1_000))
        session.pauseWireGuardDevice(ipad.id, for: .halfHour)
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 2_000)]
        session.watch()
        now = minutes(30)
        secrets.savesLeft = 1 // one save works, as the resume alone did, and the next fails
        session.watch()
        XCTAssertEqual(devices.setup.peers.first { $0.id == ipad.id }?.paused, .atLimit, "one save, straight to the limit")
        XCTAssertNotNil(server.lastSetup?.serverPeers.first { $0.id == ipad.id }?.paused, "Go keeps it out")
    }

    /// A tunnel for one family while the other goes around it: the devices stay out, and the session
    /// says which family the tunnel carries, for the screen (#334).
    func testAVPNForOneFamilyKeepsTheDevicesOutAndSaysWhich() {
        onlyThroughVPN = true
        onlyFamily = .ipv4
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        XCTAssertTrue(session.blockedWithoutVPN)
        XCTAssertNil(session.vpnInterface)
        XCTAssertEqual(session.vpnOnlyFamily, .ipv4)
        onlyFamily = nil
        vpn = "utun5"
        session.checkVPN()
        XCTAssertFalse(session.blockedWithoutVPN)
        XCTAssertNil(session.vpnOnlyFamily, "a VPN for both: nothing to say")
    }

    /// A VPN for IPv4 while IPv6 has no route (#473) says in the log why the devices wait, and once
    /// more when it counts, without logging each check.
    func testTheLogSaysWhyAVPNForIPv4WaitsAndWhenItCounts() {
        var logged: [String] = []
        onlyThroughVPN = true
        noIPv6Route = .waiting
        makeSession(log: { logged.append($0) })
        address = hotspot
        session.syncWithHotspot()
        session.checkVPN()
        XCTAssertTrue(session.blockedWithoutVPN)
        vpn = "utun3"
        noIPv6Route = .counted
        session.checkVPN()
        session.checkVPN()
        XCTAssertFalse(session.blockedWithoutVPN)
        XCTAssertEqual(logged.filter { $0.hasPrefix("IPv6 ") }, [
            "IPv6 has no route while a VPN carries IPv4: the VPN counts once that has held for 10 s",
            "IPv6 still has no route, so the VPN for IPv4 counts",
        ])
    }

    /// Off screen with the switch off, a round doesn't read the routes again: `Model` hears of a
    /// change from the system. With it on, each round does.
    func testARoundReadsTheVPNOnlyWhenItCounts() {
        makeSession(sceneActive: false)
        address = hotspot
        session.watch()
        XCTAssertNil(session.vpnInterface)
        vpn = "utun5"
        session.watch()
        XCTAssertNil(session.vpnInterface, "not read again")
        onlyThroughVPN = true
        session.watch()
        XCTAssertEqual(session.vpnInterface, "utun5")
    }

    /// The proxy carries for devices without WireGuard, so it's kept out the same way.
    func testOnlyThroughAVPNPausesTheProxyWithoutOne() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertNil(server.lastSetup?.proxy?.paused, "off: it carries")

        onlyThroughVPN = true
        session.checkVPN()
        XCTAssertNotNil(server.lastSetup?.proxy?.paused, "no VPN: paused")
        XCTAssertNil(devices.setup.proxy?.paused, "the saved proxy isn't paused")

        vpn = "utun5"
        session.checkVPN()
        XCTAssertNil(server.lastSetup?.proxy?.paused, "a VPN: it carries again")
    }

    /// Stop on a widget stops at once, stays stopped with the hotspot on, and tells nothing.
    func testStopFromAWidgetStopsUntilStartTether() {
        shareInTheBackground()
        XCTAssertTrue(session.awake)
        XCTAssertTrue(session.stopNow(), "it was sharing")
        XCTAssertFalse(session.sharing)
        XCTAssertFalse(server.running)
        XCTAssertFalse(sound.playing, "so iOS suspends Tether")
        XCTAssertFalse(session.awake)
        XCTAssertFalse(session.up)
        XCTAssertEqual(session.idleStopped?.byYou, true)
        XCTAssertTrue(session.shortcutState().stoppedByYou)
        now = minutes(5)
        session.watch()
        XCTAssertFalse(server.running, "the hotspot is still on, but it stays stopped")
        XCTAssertFalse(session.stopNow(), "stopping again changes nothing")
        XCTAssertTrue(session.wake(byYou: true))
        XCTAssertTrue(server.running)
        XCTAssertTrue(session.awake)
        XCTAssertFalse(session.shortcutState().stoppedByYou)
    }

    // MARK: Stop Tether in Shortcuts

    private var stopReply: String { ShortcutReply.stop(session.shortcutState()) }
    private let stoppedReply = "Tether is stopped. Open it, or run Start Tether, to share again."

    /// A launch for the action hasn't looked at the hotspot yet. Stop mustn't start sharing to stop it.
    func testStopTetherOnAColdLaunchNeverStartsSharing() {
        makeSession(sceneActive: false)
        address = hotspot
        XCTAssertFalse(session.stopNow(), "it wasn't sharing")
        session.watch()
        XCTAssertTrue(server.setups.isEmpty, "never started")
        XCTAssertFalse(sound.playing)
        XCTAssertEqual(stopReply, stoppedReply)
        XCTAssertNil(session.lastStop)
    }

    /// The note says who stopped it, after a relaunch too, and a second Stop changes nothing.
    func testStopTetherTwiceKeepsTheFirstStop() {
        shareInTheBackground()
        now = minutes(5)
        XCTAssertTrue(session.stopNow())
        XCTAssertEqual(stopReply, stoppedReply)
        now = minutes(6)
        XCTAssertFalse(session.stopNow())
        XCTAssertEqual(stopReply, stoppedReply)
        XCTAssertEqual(session.idleStopped?.at, minutes(5))
        XCTAssertEqual(LastStop.load(from: noteDefaults), LastStop(at: minutes(5), reason: .byYou))
        makeSession(sceneActive: false)
        XCTAssertEqual(session.lastStop, LastStop(at: minutes(5), reason: .byYou), "after a relaunch")
    }

    /// The hotspot on but WireGuard not started: `stopNow` says it was running, and the reply doesn't
    /// claim any sharing stopped.
    func testStopTetherWithAFailedServerSaysItIsStopped() {
        makeSession(sceneActive: false)
        server.startError = FakeServer.Failure()
        address = hotspot
        session.wake(byYou: true)
        XCTAssertTrue(session.stopNow())
        XCTAssertEqual(stopReply, stoppedReply)
        XCTAssertNil(session.lastStop)
    }

    /// Open on screen, or behind Control Center (which `Model` hands to `ignoreStop`), it goes on sharing.
    func testStopTetherWhileTetherIsOpenSaysItDidNothing() {
        makeSession(sceneActive: true)
        address = hotspot
        session.syncWithHotspot()
        XCTAssertFalse(session.stopNow())
        XCTAssertEqual(stopReply, Copy.stopIgnored)
        session.leftScreen()
        session.ignoreStop()
        XCTAssertEqual(stopReply, Copy.stopIgnored)
        XCTAssertTrue(session.sharing)
    }

    // MARK: The last stop, for Home (H3, M11)

    /// An idle stop is saved as it happens, since iOS can end Tether soon after. Opening Tether starts
    /// sharing again but keeps the note, and so does a relaunch, until Got it.
    func testAnIdleStopIsKeptForHomeUntilGotIt() {
        idleAfter = .tenMinutes
        shareInTheBackground()
        XCTAssertNil(session.lastStop)
        now = minutes(10)
        session.watch()
        let stop = LastStop(at: minutes(10), reason: .idle(.tenMinutes))
        XCTAssertEqual(session.lastStop, stop)
        XCTAssertEqual(LastStop.load(from: noteDefaults), stop, "saved at once")
        session.wake(byYou: true)
        XCTAssertNil(session.idleStopped, "sharing again")
        XCTAssertEqual(session.lastStop, stop, "the note stays")
        makeSession() // a relaunch
        XCTAssertEqual(session.lastStop, stop)
        session.dismissLastStop()
        XCTAssertNil(session.lastStop)
        XCTAssertNil(LastStop.load(from: noteDefaults))
        makeSession()
        XCTAssertNil(session.lastStop, "gone after a relaunch too")
    }

    /// A newer stop takes the note's place: at low battery, then from a widget.
    func testANewerStopTakesTheNotesPlace() {
        batteryLevel = .twenty
        battery = LowBatteryStop.Battery(percent: 17, charging: false)
        shareInTheBackground()
        XCTAssertEqual(session.lastStop, LastStop(at: start, reason: .lowBattery(percent: 17)), "what the battery read, not the setting")
        battery = LowBatteryStop.Battery(percent: 20, charging: true)
        session.wake(byYou: true)
        session.watch()
        now = minutes(5)
        XCTAssertTrue(session.stopNow())
        XCTAssertEqual(session.lastStop, LastStop(at: minutes(5), reason: .byYou))
        XCTAssertEqual(LastStop.load(from: noteDefaults), LastStop(at: minutes(5), reason: .byYou))
    }

    /// Start on a widget or in Control Center takes away the note about a Stop from there: the person
    /// who stopped it started it again. A note about a stop Tether made stays, as opening Tether leaves it.
    func testAStartFromAWidgetTakesAwayOnlyTheNoteAboutAStop() {
        idleAfter = .tenMinutes
        shareInTheBackground()
        now = minutes(10)
        session.watch()
        let idle = LastStop(at: minutes(10), reason: .idle(.tenMinutes))
        XCTAssertEqual(session.lastStop, idle)
        session.wake(byYou: true)
        XCTAssertEqual(session.lastStop, idle, "it stopped by itself")
        session.watch()
        now = minutes(15)
        XCTAssertTrue(session.stopNow())
        XCTAssertEqual(session.lastStop?.reason, .byYou)
        session.cameOnScreen()
        XCTAssertEqual(session.lastStop?.reason, .byYou, "opening Tether keeps it")
        session.leftScreen()
        session.wake(byYou: true)
        XCTAssertNil(session.lastStop)
        XCTAssertNil(LastStop.load(from: noteDefaults))
    }

    /// Stop on a widget or in Control Center does nothing while Tether is on screen, and Home says so
    /// until Got it (M11). Nothing is saved: Tether is open, and it says so now.
    func testAStopWhileOnScreenIsToldNotDone() {
        makeSession(sceneActive: true)
        address = hotspot
        session.syncWithHotspot()
        XCTAssertFalse(session.stopIgnored)
        XCTAssertFalse(session.stopNow())
        XCTAssertTrue(session.stopIgnored)
        XCTAssertNil(session.lastStop, "nothing stopped")
        session.wake(byYou: true)
        XCTAssertTrue(session.stopIgnored, "until Got it")
        session.dismissStopIgnored()
        XCTAssertFalse(session.stopIgnored)
        // Model calls this for a Stop behind Control Center, where the session is off screen already.
        session.ignoreStop()
        XCTAssertTrue(session.stopIgnored)
        // A Stop that works later takes the note away: it did something after all.
        session.leftScreen()
        XCTAssertTrue(session.stopNow())
        XCTAssertFalse(session.stopIgnored)
        XCTAssertEqual(session.lastStop?.reason, .byYou)
    }

    /// A Stop while WireGuard couldn't start stopped nothing anyone used either.
    func testAStopWhileWireGuardIsNotRunningLeavesNoNote() {
        makeSession(sceneActive: false)
        server.startError = FakeServer.Failure()
        address = hotspot
        session.wake(byYou: true)
        XCTAssertTrue(session.running)
        XCTAssertFalse(session.sharing)
        session.stopNow()
        XCTAssertNotNil(session.idleStopped)
        XCTAssertNil(session.lastStop)
    }

    /// A Stop with the hotspot off stopped nothing anyone used, so there's no note about it.
    func testAStopWithTheHotspotOffLeavesNoNote() {
        makeSession(sceneActive: false)
        session.wake(byYou: true)
        XCTAssertFalse(session.stopNow(), "it wasn't sharing")
        XCTAssertNotNil(session.idleStopped)
        XCTAssertNil(session.lastStop)
    }

    // MARK: A new config for a device (M1)

    /// The code claimed while the sheet gives a device a new config takes that device's place: its
    /// id, name, limit, pause and data count stay, and its old key is gone from the server.
    func testANewConfigKeepsTheDevice() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad", host: "2001:db8::1"))
        saved.limitPeer(ipad.id, 10_000_000_000)
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        server.connected = [ipad.address]
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 10, bytesDown: 1000)]
        session.sampleTraffic()
        server.connected = []
        server.peerTraffic = [:] // a removed key's counters go with it

        session.openAddWindow(replacing: ipad.id)
        XCTAssertEqual(session.replacing, ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        server.peerTraffic = [ready.address: TrafficTotals(bytesUp: 1, bytesDown: 100)]
        session.sampleTraffic()

        let peer = try XCTUnwrap(session.wireGuardPeers.first)
        XCTAssertEqual(session.wireGuardPeers.count, 1, "not a second device")
        XCTAssertEqual(peer.id, ipad.id)
        XCTAssertEqual(peer.name, "iPad")
        XCTAssertEqual(peer.limit, 10_000_000_000)
        XCTAssertEqual(peer.publicKey, ready.publicKey)
        XCTAssertEqual(peer.address, ready.address)
        XCTAssertEqual(peer.host, hotspot, "it points where Tether listens now")
        XCTAssertFalse(server.lastSetup?.serverPeers.contains { $0.publicKey == ipad.publicKey } ?? true, "the old key never connects again")
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, TrafficTotals(bytesUp: 11, bytesDown: 1100), "its data count goes on")
        XCTAssertNil(session.replacing, "done")
        XCTAssertNil(session.newConfig(peer))
        XCTAssertNotEqual(session.wireGuardReady?.address, ipad.address, "the next code starts with nobody's bytes")
    }

    /// A code still let in from a sheet closed minutes ago may be on another device already: giving a
    /// device a new config makes a new code, so that other device can't take its place.
    func testANewConfigNeverUsesACodeFromAnEarlierSheet() throws {
        var saved = WireGuardSetup.new()
        let pc = try XCTUnwrap(saved.addPeer(name: "Windows PC"))
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let earlier = try XCTUnwrap(session.wireGuardReady)
        session.closeAddWindow()
        XCTAssertTrue(session.addWindowOpen, "the earlier code still works")
        session.openAddWindow(replacing: pc.id)
        let fresh = try XCTUnwrap(session.wireGuardReady)
        XCTAssertNotEqual(fresh.publicKey, earlier.publicKey)
        XCTAssertFalse(server.lastSetup?.serverPeers.contains { $0.publicKey == earlier.publicKey } ?? true, "the earlier code no longer works")
        server.connected = [fresh.address]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.id), [pc.id])
        XCTAssertEqual(session.wireGuardPeers.first?.publicKey, fresh.publicKey)
    }

    /// Closing the sheet leaves the device as it was, and its code stops working at once: scanned
    /// and claimed later, it would be a second device next to the iPad, with no limit or pause.
    func testClosingTheSheetLeavesTheDeviceAsItWas() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        saved.limitPeer(ipad.id, 5_000_000_000)
        saved.pausePeer(ipad.id, .byYou)
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        session.closeAddWindow()
        XCTAssertNil(session.replacing)
        XCTAssertNotEqual(session.wireGuardReady?.publicKey, ready.publicKey, "a new code")
        // The server lets in by key, so a device that scanned the old code can't handshake any more.
        // (The fake server connects by address, and the new code may take the same one, so connecting
        // it here would claim the new code, which nobody has.)
        XCTAssertFalse(server.lastSetup?.serverPeers.contains { $0.publicKey == ready.publicKey } ?? true, "the scanned one no longer works")
        XCTAssertEqual(session.wireGuardPeers.count, 1, "no second device")
        XCTAssertEqual(session.wireGuardPeers.first?.publicKey, ipad.publicKey)
        XCTAssertEqual(session.wireGuardPeers.first?.limit, 5_000_000_000)
    }

    /// Leaving the screen isn't closing the sheet: the code for a new config still works.
    func testLeavingTheScreenKeepsTheNewConfigsCode() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        session.leftScreen()
        XCTAssertEqual(session.replacing, ipad.id)
        XCTAssertEqual(session.wireGuardReady, ready)
    }

    /// The new code for a new config can't be saved: the earlier code leaves the server anyway, as
    /// when a window opens from closed.
    func testAnEarlierCodeLeavesTheServerEvenWhenTheNewOneCantBeSaved() throws {
        var saved = WireGuardSetup.new()
        let pc = try XCTUnwrap(saved.addPeer(name: "Windows PC"))
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let earlier = try XCTUnwrap(session.wireGuardReady)
        session.closeAddWindow()
        secrets.savesFail = true
        session.openAddWindow(replacing: pc.id)
        XCTAssertNil(session.wireGuardReady)
        XCTAssertFalse(server.lastSetup?.serverPeers.contains { $0.publicKey == earlier.publicKey } ?? true)
    }

    /// The new address's counter starts at zero, so its first read counts in full, even when it's
    /// bigger than the old key's last read.
    func testANewConfigCountsItsFirstReadInFull() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        server.connected = [ipad.address]
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 10, bytesDown: 1000)]
        session.sampleTraffic()
        server.connected = []
        server.peerTraffic = [:]
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        server.peerTraffic = [ready.address: TrafficTotals(bytesUp: 30, bytesDown: 3000)]
        session.sampleTraffic()
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, TrafficTotals(bytesUp: 40, bytesDown: 4000))
    }

    /// A download from the page gives the device its new config too, named after it.
    func testADownloadGivesTheDeviceItsNewConfig() throws {
        var saved = WireGuardSetup.new()
        let pc = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow(replacing: pc.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        let download = page.ask(.config())
        XCTAssertEqual(download.status, .ok)
        XCTAssertTrue(download.extraHeaders.contains("Content-Disposition: attachment; filename=\"Tether-iPad.conf\""))
        XCTAssertEqual(session.wireGuardPeers.map(\.id), [pc.id])
        XCTAssertEqual(session.wireGuardPeers.first?.publicKey, ready.publicKey)
        XCTAssertNil(session.replacing)
    }

    /// A new config started right after a download from the same computer is its own download, not a
    /// repeat of the last one: the earlier answer was another device's config.
    func testANewConfigRightAfterADownloadIsNotTheLastDownloadAgain() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let first = page.ask(.config(nonce: "a"))
        XCTAssertTrue(first.extraHeaders.contains("Content-Disposition: attachment; filename=\"Tether-Device.conf\""))
        session.closeAddWindow()
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        let second = page.ask(.config(nonce: "a"))
        XCTAssertTrue(second.extraHeaders.contains("Content-Disposition: attachment; filename=\"Tether-iPad.conf\""), "the iPad's new config")
        XCTAssertEqual(session.wireGuardPeers.first { $0.id == ipad.id }?.publicKey, ready.publicKey, "the iPad took the new key")
    }

    /// The other way round (#370): Add a device started right after a new config was downloaded from
    /// the same computer is a new device, not the replaced device's config again.
    func testAddADeviceRightAfterANewConfigsDownloadIsNotThatDownloadAgain() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow(replacing: ipad.id)
        let first = page.ask(.config(nonce: "a"))
        XCTAssertTrue(first.extraHeaders.contains("Content-Disposition: attachment; filename=\"Tether-iPad.conf\""))
        session.closeAddWindow()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        let second = page.ask(.config(nonce: "a"))
        XCTAssertTrue(second.extraHeaders.contains("Content-Disposition: attachment; filename=\"Tether-Device.conf\""), "a new device's config")
        XCTAssertNotEqual(second.body, first.body)
        XCTAssertEqual(session.wireGuardPeers.count, 2, "listed next to the iPad")
        XCTAssertEqual(session.wireGuardPeers.last?.publicKey, ready.publicKey)
    }

    /// The code for a paused device's new config is let in paused, before anyone claims it: a device
    /// that scanned it gets nothing through until the device is resumed.
    func testANewConfigForAPausedDeviceIsPausedBeforeItsClaimed() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        saved.pausePeer(ipad.id, .byYou)
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        let letIn = try XCTUnwrap(server.lastSetup?.ready)
        XCTAssertEqual(letIn.publicKey, ready.publicKey)
        XCTAssertEqual(letIn.paused, .byYou)
        session.resumeWireGuardDevice(ipad.id)
        XCTAssertEqual(server.lastSetup?.ready?.publicKey, ready.publicKey)
        XCTAssertNil(server.lastSetup?.ready?.paused, "resumed, it gets through")
    }

    /// On a full subnet the replaced device's address is the only free one. It leaves the server's
    /// list before the next code takes it, so the next device doesn't start with what was counted there.
    func testOnAFullSubnetTheOldAddressLeavesTheServerBeforeTheNextCodeTakesIt() throws {
        let (saved, first) = try fullSubnet(peers: 252)
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow(replacing: first.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        let before = server.setups.count
        server.connected = [ready.address]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.first { $0.id == first.id }?.address, ready.address, "claimed")
        try assertLeftBeforeTaken(first.address, since: before)
    }

    /// The same with the new config downloaded from the page.
    func testOnAFullSubnetADownloadedConfigsOldAddressLeavesTheServerFirst() throws {
        let (saved, first) = try fullSubnet(peers: 252)
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow(replacing: first.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        let before = server.setups.count
        XCTAssertEqual(page.ask(.config()).status, .ok)
        XCTAssertEqual(session.wireGuardPeers.first { $0.id == first.id }?.address, ready.address, "claimed")
        try assertLeftBeforeTaken(first.address, since: before)
    }

    /// And with a device removed, where there was no code at all.
    func testOnAFullSubnetARemovedDevicesAddressLeavesTheServerFirst() throws {
        let (saved, first) = try fullSubnet(peers: 253)
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        XCTAssertNil(session.wireGuardReady, "no free address")
        let before = server.setups.count
        XCTAssertTrue(session.removeWireGuardDevice(first.id))
        try assertLeftBeforeTaken(first.address, since: before)
    }

    /// A setup with `peers` devices, at most all 253 addresses, and its first device.
    private func fullSubnet(peers: Int) throws -> (WireGuardSetup, WireGuardSetup.Peer) {
        var saved = WireGuardSetup.new()
        for n in 1...peers { _ = try XCTUnwrap(saved.addPeer(name: "Device \(n)")) }
        return (saved, saved.peers[0])
    }

    /// The next code took `address`, and since setup `before` the server first had a list without it.
    private func assertLeftBeforeTaken(_ address: String, since before: Int, line: UInt = #line) throws {
        let next = try XCTUnwrap(session.wireGuardReady, line: line)
        XCTAssertEqual(next.address, address, "the only free one", line: line)
        let after = Array(server.setups.dropFirst(before))
        let withNext = try XCTUnwrap(after.firstIndex { $0.ready?.publicKey == next.publicKey }, line: line)
        XCTAssertTrue(after[..<withNext].contains { !$0.serverPeers.contains { $0.address == address } },
                      "a list without the old address came first", line: line)
    }

    // MARK: Rows against their limits (M2), and kept out (H1)

    func testTheLimitStandingFollowsWhatTheDeviceUsed() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        saved.limitPeer(ipad.id, 1_000_000)
        let pc = try XCTUnwrap(saved.addPeer(name: "Windows PC"))
        makeSession(saved: saved)
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(session.limitStanding(of: ipad.id), .under)
        server.connected = [ipad.address]
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 950_000), pc.address: TrafficTotals(bytesUp: 0, bytesDown: 5_000_000)]
        session.sampleTraffic()
        XCTAssertEqual(session.limitStanding(of: ipad.id), .near)
        XCTAssertEqual(session.limitStanding(of: pc.id), .under, "no limit")
        XCTAssertEqual(session.shortcutDevices()?.first?.status, "Connected, near its limit", "List Tether Devices says the row's words")
    }

    /// List Tether Devices says a connected device is kept out while no VPN is on (H1).
    func testListTetherDevicesSaysAKeptOutDeviceIsKeptOut() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        onlyThroughVPN = true
        makeSession(saved: saved)
        server.connected = [ipad.address]
        address = hotspot
        session.syncWithHotspot()
        XCTAssertTrue(session.blockedWithoutVPN)
        XCTAssertEqual(session.shortcutDevices()?.map(\.status), ["Kept out, no VPN"])
        onlyFamily = .ipv4
        session.checkVPN()
        XCTAssertEqual(session.shortcutDevices()?.map(\.status), ["Kept out, VPN for IPv4 only"], "the status card's VPN")
        onlyFamily = nil
        vpn = "utun5"
        session.checkVPN()
        XCTAssertEqual(session.shortcutDevices()?.map(\.status), ["Connected"])
    }

    /// The widgets are told right after a Stop, with no round in between, so nobody is listed as
    /// connected to the stopped server.
    func testAStopLeavesNobodyConnected() throws {
        var saved = WireGuardSetup.new()
        let ipad = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(sceneActive: false, saved: saved)
        server.connected = [ipad.address]
        address = hotspot
        session.wake(byYou: true)
        session.watch()
        XCTAssertEqual(session.connectedPeers.map(\.id), [ipad.id])
        XCTAssertTrue(session.stopNow())
        XCTAssertEqual(session.connectedPeers.map(\.id), [])
        XCTAssertEqual(session.connectedNow, [])
    }

    /// The Live Activity lasts through a call, which takes the sound for a while.
    func testTetherIsUpWhileTheSoundIsSilent() {
        makeSession(sceneActive: false)
        sound.silent = true
        address = hotspot
        session.wake(byYou: true)
        session.watch()
        XCTAssertFalse(session.awake, "the widgets don't say Sharing")
        XCTAssertTrue(session.up, "but nothing stopped it")
    }

    /// On screen nothing stops Tether but the hotspot, and opening it is what starts it again, so a
    /// Stop from Control Center over the open app does nothing.
    func testStopFromAWidgetDoesNothingWhileTetherIsOnScreen() {
        makeSession(sceneActive: true)
        address = hotspot
        session.syncWithHotspot()
        XCTAssertFalse(session.stopNow())
        XCTAssertTrue(session.sharing)
        XCTAssertNil(session.idleStopped)
        XCTAssertTrue(session.awake)
    }

    /// The sound didn't start, so iOS suspends Tether soon (#164): the widgets mustn't say it shares.
    func testTheWidgetsAreNotToldSharingWhenTetherCantKeepRunning() {
        makeSession(sceneActive: false)
        sound.silent = true
        address = hotspot
        session.wake(byYou: true)
        session.watch()
        XCTAssertTrue(session.sharing, "the server runs for now")
        XCTAssertFalse(session.staysRunning)
        XCTAssertFalse(session.awake)
        session.cameOnScreen()
        XCTAssertTrue(session.staysRunning, "on screen it runs whatever the sound does")
        XCTAssertTrue(session.awake)
    }

    /// The widgets list the connected devices in the list's order, and two with one name stay two.
    func testTheWidgetsGetTheConnectedDevices() throws {
        var saved = WireGuardSetup.new()
        let first = try XCTUnwrap(saved.addPeer(name: "iPhone"))
        let second = try XCTUnwrap(saved.addPeer(name: "iPhone"))
        _ = try XCTUnwrap(saved.addPeer(name: "iPad"))
        makeSession(saved: saved)
        server.connected = [second.address, first.address]
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(session.connectedPeers.map(\.id), [first.id, second.id])
    }

    func testStartTetherSharesAgain() {
        idleAfter = .tenMinutes
        shareInTheBackground()
        now = minutes(10)
        session.watch()
        XCTAssertTrue(session.wake(byYou: true))
        XCTAssertNil(session.idleStopped)
        XCTAssertTrue(server.running)
        XCTAssertFalse(session.shortcutState().idleStopped)
    }

    /// Woken right after a stop, before any round saw sharing off, it still stops again later.
    func testItStopsAgainAfterSharingAgain() {
        idleAfter = .tenMinutes
        shareInTheBackground()
        now = minutes(10)
        session.watch()
        now = minutes(11)
        session.wake(byYou: true)
        session.watch()
        now = minutes(20.9)
        session.watch()
        XCTAssertTrue(session.sharing)
        now = minutes(21)
        session.watch()
        XCTAssertFalse(session.sharing)
        XCTAssertEqual(session.idleStopped, IdleStopped(at: minutes(21), after: .tenMinutes))
    }

    func testAConnectedDeviceKeepsItSharing() {
        idleAfter = .tenMinutes
        shareInTheBackground()
        server.connected = ["10.7.0.2"]
        now = minutes(5)
        session.watch()
        now = minutes(60)
        session.watch()
        XCTAssertTrue(session.sharing)
        server.connected = []
        session.watch()
        now = minutes(69.9)
        session.watch()
        XCTAssertTrue(session.sharing)
        now = minutes(70)
        session.watch()
        XCTAssertFalse(session.sharing)
    }

    func testNeverStopsByDefault() {
        shareInTheBackground()
        now = minutes(24 * 60)
        session.watch()
        XCTAssertTrue(session.sharing)
        XCTAssertNil(session.idleStopped)
    }

    func testOnScreenItNeverStops() {
        idleAfter = .tenMinutes
        makeSession(sceneActive: true)
        address = hotspot
        session.watch()
        now = minutes(60)
        session.watch()
        XCTAssertTrue(session.sharing)
    }

    // MARK: What the screen sees

    /// Model relies on this to redraw, as `@Published` would: each change is announced while the old value is still there.
    func testEveryChangeIsAnnouncedBeforeItHappens() throws {
        makeSession(locked: true)
        session.openAddWindow()
        var announced: [String] = []
        session.willChange = { [unowned self] in
            announced.append("\(session.running) \(session.wireGuardProblem.map { "\($0)" } ?? "-") \(session.wireGuardPeers.count)")
        }
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(announced.last, "false \(locked) 0", "running")
        secrets.failing = false
        announced = []
        session.syncWithHotspot()
        XCTAssertTrue(announced.contains("true \(locked) 0"), "the problem going")
        server.connected = [try XCTUnwrap(session.wireGuardReady).address]
        session.sampleTraffic() // claims it
        let peer = try XCTUnwrap(session.wireGuardPeers.first)
        announced = []
        session.removeWireGuardDevice(peer.id)
        XCTAssertTrue(announced.contains("true - 1"), "the devices")
        XCTAssertTrue(session.wireGuardPeers.isEmpty)
        // The speeds, the connected devices and their stats change with a sample, each announced.
        announced = []
        now = now.addingTimeInterval(1)
        server.totals = TrafficTotals(bytesUp: 1000, bytesDown: 1000)
        server.connected = ["10.7.0.99"] // nobody's, so nothing else changes
        session.sampleTraffic()
        XCTAssertEqual(announced.count, 4, "down, up, the connected devices and their stats")
    }

    // MARK: Speeds

    func testSpeedHistoryKeepsThirtySecondsIncludingUnchangedAndIdleReadings() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertTrue(session.speedHistory.samples.isEmpty, "the baseline isn't a speed reading")
        for second in 1...45 {
            now = start.addingTimeInterval(Double(second))
            server.totals = TrafficTotals(bytesUp: UInt64(second * 125), bytesDown: UInt64(second * 250))
            session.sampleTraffic()
        }
        XCTAssertEqual(session.speedHistory.samples.count, 31)
        XCTAssertEqual(session.speedHistory.samples.first?.at, start.addingTimeInterval(15))
        XCTAssertTrue(session.speedHistory.samples.allSatisfy { $0.up == 1000 && $0.down == 2000 })
        now = now.addingTimeInterval(1)
        session.sampleTraffic()
        XCTAssertEqual(session.speedHistory.samples.last?.up, 0)
        XCTAssertEqual(session.speedHistory.samples.last?.down, 0)
        now = now.addingTimeInterval(40)
        session.sampleTraffic()
        XCTAssertEqual(session.speedHistory.samples.count, 1, "a delayed sample prunes by elapsed time too")
    }

    func testSpeedHistoryClearsAcrossBackgroundAndHotspotRestart() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        now = now.addingTimeInterval(1)
        session.sampleTraffic()
        XCTAssertFalse(session.speedHistory.samples.isEmpty)
        session.leftScreen()
        XCTAssertTrue(session.speedHistory.samples.isEmpty)
        now = now.addingTimeInterval(600)
        session.cameOnScreen()
        session.sampleTraffic()
        XCTAssertTrue(session.speedHistory.samples.isEmpty, "returning establishes a fresh baseline")
        now = now.addingTimeInterval(1)
        session.sampleTraffic()
        XCTAssertEqual(session.speedHistory.samples.count, 1)
        address = "172.20.10.3"
        session.syncWithHotspot()
        XCTAssertTrue(session.speedHistory.samples.isEmpty)
        session.sampleTraffic()
        now = now.addingTimeInterval(1)
        session.sampleTraffic()
        address = nil
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertTrue(session.speedHistory.samples.isEmpty)
    }

    // MARK: A config that no longer works

    /// A device knocking with a config that no longer works shows for a minute after its last
    /// handshake (#89). It keeps trying every 5 s while it has something to send, so a minute is
    /// "it's still trying", and once it gives up the line goes.
    func testAStaleConfigShowsForAMinuteAfterItKnocks() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertFalse(session.showsStaleConfig)
        server.stale = StaleConfig(kind: .device, at: now)
        session.sampleTraffic()
        XCTAssertEqual(session.staleConfig, StaleConfig(kind: .device, at: now))
        XCTAssertTrue(session.showsStaleConfig)
        now = now.addingTimeInterval(59)
        XCTAssertTrue(session.showsStaleConfig)
        now = now.addingTimeInterval(1)
        XCTAssertFalse(session.showsStaleConfig, "a minute with no knock")
        // Another knock brings it back.
        server.stale = StaleConfig(kind: .server, at: now)
        session.sampleTraffic()
        XCTAssertTrue(session.showsStaleConfig)
    }

    /// A stopped server knows of no knock, and its last one goes with it.
    func testAStaleConfigGoesWithTheHotspot() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        server.stale = StaleConfig(kind: .device, at: now)
        session.sampleTraffic()
        XCTAssertTrue(session.showsStaleConfig)
        address = nil
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertNil(session.staleConfig)
        XCTAssertFalse(session.showsStaleConfig)
    }

    /// The page reads the knock when it's asked (#63): off screen, nothing keeps it between reads.
    func testThePageReadsAKnockWhenItsAsked() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.leftScreen()
        server.stale = StaleConfig(kind: .device, at: now, from: "172.20.10.3:51820")
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.3")).contains("This device's config no longer works."))
        XCTAssertFalse(body(page.ask(.page, from: "172.20.10.4")).contains("no longer works"))
        // Another device knocked since: each one's page still tells it.
        server.earlierStale = [StaleConfig(kind: .device, at: now, from: "172.20.10.3:51820")]
        server.stale = StaleConfig(kind: .device, at: now, from: "172.20.10.4:51820")
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.3")).contains("This device's config no longer works."))
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.4")).contains("This device's config no longer works."))
        server.earlierStale = []
        server.stale = StaleConfig(kind: .server, at: now)
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.4")).contains("A device here has an old config."))
        XCTAssertFalse(body(page.ask(.page, from: hotspot)).contains("old config"), "it came through a tunnel that works")
    }

    /// The page says a device is connected when it asks from where a device whose tunnel is live
    /// connects from (#63): its WireGuard sends the page's address around the tunnel. Live is an
    /// unpaused device that sent anything in the last minute, keepalives too, see `PeerActivity`.
    func testThePageSaysWhetherThisDeviceIsConnected() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let ipad = try XCTUnwrap(devices.connectReady())
        let laptop = try XCTUnwrap(devices.connectReady())
        // Both behind one travel router: one address for both.
        server.connected = [ipad.address, laptop.address]
        server.endpoints = [ipad.address: "172.20.10.3:51820", laptop.address: "172.20.10.3:51821"]
        server.received = [ipad.address: 100, laptop.address: 100]
        session.sampleTraffic()
        let connected = "This device is connected to Tether."
        let notConnected = "This device isn't connected to Tether."
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.3")).contains(notConnected), "a count read once says nothing of when it went up")
        now = now.addingTimeInterval(10)
        server.received[ipad.address] = 132
        session.sampleTraffic()
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.3")).contains(connected), "one live device at that address is enough")
        XCTAssertTrue(body(page.ask(.page, from: hotspot)).contains(connected), "through a tunnel or the proxy")
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.4")).contains(notConnected))
        now = now.addingTimeInterval(PeerActivity.liveFor + 1)
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.3")).contains(notConnected), "quiet for a minute: its tunnel is off")
        server.received[ipad.address] = 164
        session.sampleTraffic()
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.3")).contains(connected))
        session.pauseWireGuardDevice(ipad.id)
        XCTAssertTrue(body(page.ask(.page, from: "172.20.10.3")).contains(notConnected), "nothing gets through a paused device")
    }

    func testSpeedsAreBitsPerSecondBetweenTwoSamples() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        server.totals = TrafficTotals(bytesUp: 1000, bytesDown: 5000)
        session.sampleTraffic()
        XCTAssertEqual(session.upSpeed, 0, "the first sample has nothing to compare with")
        XCTAssertEqual(session.downSpeed, 0)
        now = now.addingTimeInterval(2)
        server.totals = TrafficTotals(bytesUp: 2000, bytesDown: 9000)
        session.sampleTraffic()
        XCTAssertEqual(session.upSpeed, 4000)
        XCTAssertEqual(session.downSpeed, 16000)
        // Off screen and back: the time away isn't averaged in.
        session.leftScreen()
        now = now.addingTimeInterval(600)
        server.totals = TrafficTotals(bytesUp: 3000, bytesDown: 10000)
        session.sampleTraffic()
        now = now.addingTimeInterval(1)
        server.totals = TrafficTotals(bytesUp: 3250, bytesDown: 10000)
        session.sampleTraffic()
        XCTAssertEqual(session.upSpeed, 2000)
        XCTAssertEqual(session.downSpeed, 0)
    }

    func testEachDeviceStatsArePublished() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        let peer = try XCTUnwrap(devices.connectReady())
        server.connected = [peer.address]
        server.peerTraffic = [peer.address: TrafficTotals(bytesUp: 5, bytesDown: 1000)]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeerStats[peer.address],
                       PeerStats(traffic: TrafficTotals(bytesUp: 5, bytesDown: 1000), connected: true))
        address = nil
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeerStats[peer.address]?.traffic, TrafficTotals(bytesUp: 5, bytesDown: 1000),
                       "with the hotspot off, what it used still shows")
        XCTAssertEqual(session.wireGuardPeerStats[peer.address]?.connected, false)
    }

    func testANewHotspotStartsFromZero() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        server.connected = ["10.7.0.2"]
        session.sampleTraffic()
        now = now.addingTimeInterval(1)
        server.totals = TrafficTotals(bytesUp: 100, bytesDown: 100)
        session.sampleTraffic()
        XCTAssertEqual(session.downSpeed, 800)
        address = "172.20.10.3"
        session.syncWithHotspot()
        XCTAssertEqual(session.downSpeed, 0, "a new address restarts without passing through off")
        XCTAssertEqual(session.upSpeed, 0)
        XCTAssertEqual(session.wireGuardConnected, ["10.7.0.2"], "until the next sample")
        address = nil
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertTrue(session.wireGuardConnected.isEmpty)
    }

    // MARK: Devices not using Tether (#109)

    /// Sharing on screen, with the iPad on WireGuard from .2 and a laptop on the proxy from .3.
    private func shareWithNeighbors() throws -> FakeKnocker {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        XCTAssertTrue(session.setProxy(on: true))
        session.openAddWindow()
        let ipad = try XCTUnwrap(session.wireGuardReady).address
        server.connected = [ipad]
        server.endpoints = [ipad: "172.20.10.2:52345"]
        server.handshakes = [ipad: now]
        server.proxyServed = ["172.20.10.3"]
        session.sampleTraffic()
        knocker.answers = [HotspotKnock(address: "172.20.10.2", answer: .open),
                           HotspotKnock(address: "172.20.10.3", answer: .refused),
                           HotspotKnock(address: "172.20.10.4", answer: .nobody),
                           HotspotKnock(address: "172.20.10.6", answer: .refused)]
        return knocker
    }

    func testTheKnockListsWhoIsOnTheHotspotButNotOnWireGuardOrTheProxy() async throws {
        let knocker = try shareWithNeighbors()
        await session.knockNeighbors()
        XCTAssertEqual(session.notUsingTether, ["172.20.10.6"])
        XCTAssertEqual(knocker.rounds.count, 1)
        XCTAssertEqual(knocker.rounds.first?.addresses, HotspotNeighbors.addresses)
        XCTAssertEqual(knocker.rounds.first?.ports, [62078, 9])
        XCTAssertEqual(knocker.rounds.first?.timeout, 1.5)
    }

    /// The proxy's devices come from Go without times (#324): one served over IPv6 empties the list too.
    func testAnIPv6ProxyDeviceEmptiesTheListThroughTheSession() async throws {
        let knocker = try shareWithNeighbors()
        server.proxyServed = ["172.20.10.3", "2607:fb91:88a2:e822::5"]
        session.sampleTraffic()
        await session.knockNeighbors()
        XCTAssertEqual(knocker.rounds.count, 1, "the knock ran, so the empty list comes from it")
        XCTAssertEqual(session.notUsingTether, [])
    }

    /// A knock can make iOS ask about Local Network, so none goes out before Continue on the screen
    /// that comes first.
    func testNoKnockBeforeTheLocalNetworkScreensContinue() async throws {
        let knocker = try shareWithNeighbors()
        session.localNetworkIntroduced = { false }
        await session.knockNeighbors()
        XCTAssertTrue(knocker.rounds.isEmpty)
        XCTAssertEqual(session.notUsingTether, [])
        session.localNetworkIntroduced = { true }
        await session.knockNeighbors()
        XCTAssertEqual(knocker.rounds.count, 1)
        XCTAssertEqual(session.notUsingTether, ["172.20.10.6"])
    }

    /// Only the on-screen line shows it, so nothing knocks off screen or while not sharing.
    func testNoKnockOffScreenOrWithoutSharing() async {
        makeSession(sceneActive: false)
        address = hotspot
        session.syncWithHotspot()
        knocker.answers = [HotspotKnock(address: "172.20.10.6", answer: .open)]
        await session.knockNeighbors()
        XCTAssertTrue(knocker.rounds.isEmpty)
        XCTAssertEqual(session.notUsingTether, [])
        makeSession()
        knocker.answers = [HotspotKnock(address: "172.20.10.6", answer: .open)]
        await session.knockNeighbors() // no hotspot
        XCTAssertTrue(knocker.rounds.isEmpty)
        XCTAssertEqual(session.notUsingTether, [])
    }

    /// Leaving the screen or the hotspot going away empties the list, and the next round starts from
    /// nothing: an address that answered before isn't held for `holdFor` after.
    func testTheListStartsOverWhenSharingStopsOrTetherLeavesTheScreen() async throws {
        let knocker = try shareWithNeighbors()
        await session.knockNeighbors()
        XCTAssertEqual(session.notUsingTether, ["172.20.10.6"])
        session.leftScreen()
        XCTAssertEqual(session.notUsingTether, [])
        session.cameOnScreen()
        knocker.answers = []
        await session.knockNeighbors()
        XCTAssertEqual(session.notUsingTether, [], "not the answer from before leaving")
        knocker.answers = [HotspotKnock(address: "172.20.10.6", answer: .refused)]
        await session.knockNeighbors()
        XCTAssertEqual(session.notUsingTether, ["172.20.10.6"])
        address = nil
        session.syncWithHotspot()
        XCTAssertEqual(session.notUsingTether, [])
    }

    /// A round still knocking when Tether leaves the screen is dropped, even if it's back by the time it answers.
    func testARoundOvertakenByLeavingTheScreenIsDropped() async throws {
        let knocker = try shareWithNeighbors()
        knocker.meanwhile = { [unowned self] in
            session.leftScreen()
            session.cameOnScreen()
        }
        await session.knockNeighbors()
        XCTAssertEqual(session.notUsingTether, [])
    }

    /// The same for sharing stopping and starting again while a round knocks.
    func testARoundOvertakenBySharingStoppingIsDropped() async throws {
        let knocker = try shareWithNeighbors()
        knocker.meanwhile = { [unowned self] in
            address = nil
            session.syncWithHotspot()
            address = hotspot
            session.syncWithHotspot()
        }
        await session.knockNeighbors()
        XCTAssertEqual(session.notUsingTether, [])
    }

    /// Every round would redraw the screen otherwise (#166), also the watcher's while not sharing.
    func testTheListIsPublishedOnlyWhenItChanges() async throws {
        makeSession()
        var changes = 0
        session.willChange = { changes += 1 }
        session.syncWithHotspot()
        session.syncWithHotspot()
        await session.knockNeighbors()
        XCTAssertEqual(changes, 0, "nothing to clear while not sharing")
        let knocker = try shareWithNeighbors()
        await session.knockNeighbors()
        changes = 0
        session.willChange = { changes += 1 }
        now = now.addingTimeInterval(10)
        await session.knockNeighbors()
        XCTAssertEqual(changes, 0)
        knocker.answers.append(HotspotKnock(address: "172.20.10.9", answer: .open))
        await session.knockNeighbors()
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(session.notUsingTether, ["172.20.10.6", "172.20.10.9"])
    }

    func testACounterGoingBackwardsIsNoSpeed() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        server.totals = TrafficTotals(bytesUp: 1000, bytesDown: 1000)
        session.sampleTraffic()
        now = now.addingTimeInterval(1)
        server.totals = TrafficTotals(bytesUp: 10, bytesDown: 10)
        session.sampleTraffic()
        XCTAssertEqual(session.upSpeed, 0)
        XCTAssertEqual(session.downSpeed, 0)
    }

    // MARK: The link to this iPhone (#378)

    /// A connected device, as one that scanned the code: its id and tunnel address.
    private func connectedDevice() throws -> WireGuardSetup.Ready {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        server.connected = [scanned.address]
        session.sampleTraffic()
        return scanned
    }

    /// A device's link is measured from its screen only while Tether is on screen, sharing, and the
    /// device is connected: not before it connects, not paused, not kept out without a VPN, and not
    /// in the background. Leaving the screen ends a running series.
    func testALinkIsMeasuredOnlyOnScreenWhileItsDeviceIsConnected() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        session.measureLink(of: scanned.id)
        XCTAssertEqual(server.probeCalls, [], "not connected yet")
        server.connected = [scanned.address]
        session.sampleTraffic()
        session.measureLink(of: scanned.id)
        XCTAssertEqual(server.probeCalls, [scanned.address])
        session.pauseWireGuardDevice(scanned.id)
        session.sampleTraffic()
        session.measureLink(of: scanned.id)
        XCTAssertEqual(server.probeCalls.count, 1, "paused, with its tunnel up")
        session.resumeWireGuardDevice(scanned.id)
        session.sampleTraffic()
        onlyThroughVPN = true
        session.checkVPN()
        XCTAssertEqual(server.carrierStops, 1, "kept out: the carrier's series in flight ends")
        session.measureLink(of: scanned.id)
        XCTAssertEqual(server.probeCalls.count, 1, "kept out without a VPN")
        onlyThroughVPN = false
        session.checkVPN()
        session.measureLink(of: scanned.id)
        XCTAssertEqual(server.probeCalls.count, 2)
        XCTAssertEqual(server.probeStops, 0)
        session.leftScreen()
        XCTAssertEqual(server.probeStops, 1, "a running series ends off screen")
        session.measureLink(of: scanned.id)
        XCTAssertEqual(server.probeCalls.count, 2, "nothing is measured off screen")
    }

    /// The link is published when its result changes, and an unchanged read publishes nothing (#166).
    /// With the hotspot gone it goes.
    func testTheLinkIsPublishedOnlyWhenItChanges() throws {
        let ipad = try connectedDevice()
        XCTAssertEqual(session.linkQuality, [:])
        server.probes = [ipad.address: LinkQuality(measuring: true)]
        session.sampleTraffic()
        XCTAssertEqual(session.linkQuality[ipad.address], LinkQuality(measuring: true))
        var changes = 0
        session.willChange = { changes += 1 }
        now = now.addingTimeInterval(1)
        session.sampleTraffic()
        XCTAssertEqual(changes, 0, "the same result")
        let done = LinkQuality(sent: 20, got: 20, ping: 4, jitter: 1, at: now)
        server.probes = [ipad.address: done]
        session.sampleTraffic()
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(session.linkQuality[ipad.address], done)
        address = nil
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(session.linkQuality, [:], "no server, nothing measured")
    }
}

extension HotspotSessionTests {
    // MARK: Who uses Tether

    /// A device counts once its tunnel is up, and not while it's paused: pausing the last one leaves
    /// nobody, with the pause named, and resuming it brings it back.
    func testPausingTheLastConnectedDeviceLeavesNobodyUsingTether() throws {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(session.usingTether, UsingTether(), "nothing added yet")
        session.openAddWindow()
        let scanned = try XCTUnwrap(session.wireGuardReady)
        server.connected = [scanned.address]
        session.sampleTraffic()
        XCTAssertEqual(session.usingTether, UsingTether(devices: 1, added: true))
        session.pauseWireGuardDevice(scanned.id)
        XCTAssertEqual(session.usingTether, UsingTether(paused: 1, added: true), "its tunnel is still up")
        session.resumeWireGuardDevice(scanned.id)
        session.sampleTraffic()
        XCTAssertEqual(session.usingTether, UsingTether(devices: 1, added: true))
        server.connected = []
        session.sampleTraffic()
        XCTAssertEqual(session.usingTether, UsingTether(added: true), "gone, and added")
    }

    // MARK: The carrier (#378)

    /// The carrier is measured once each time Tether is on screen while sharing, at the first sample:
    /// not again at the next, not off screen, and not while the devices are kept out without a VPN,
    /// where it waits for the VPN. Again on the next visit, when sharing starts again, and on Measure
    /// again. Leaving the screen ends a running series.
    func testTheCarrierIsMeasuredOnceEachTimeOnScreenWhileSharing() {
        makeSession()
        session.sampleTraffic()
        session.measureCarrier()
        XCTAssertEqual(server.carrierCalls, [], "not sharing")
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls, ["1.1.1.1"])
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 1, "once on each visit")
        session.leftScreen()
        XCTAssertEqual(server.probeStops, 1, "a running series ends off screen")
        session.sampleTraffic()
        session.measureCarrier()
        XCTAssertEqual(server.carrierCalls.count, 1, "nothing is measured off screen")
        session.cameOnScreen()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 2, "again on the next visit")
        session.measureCarrier()
        XCTAssertEqual(server.carrierCalls.count, 3, "Measure again")
        onlyThroughVPN = true
        session.checkVPN()
        session.leftScreen()
        session.cameOnScreen()
        session.sampleTraffic()
        session.measureCarrier()
        XCTAssertEqual(server.carrierCalls.count, 3, "kept out without a VPN")
        onlyThroughVPN = false
        session.checkVPN()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 4, "once the devices get through")
        address = nil
        session.syncWithHotspot()
        session.sampleTraffic()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 5, "again when sharing starts again")
    }

    /// The carrier is published when its result changes, with the data line's radio as its series
    /// started, and an unchanged read publishes nothing (#166). With the hotspot gone it goes.
    func testTheCarrierIsPublishedOnlyWhenItChanges() {
        radio = "CTRadioAccessTechnologyLTE"
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(session.carrierQuality, CarrierQuality(measuring: true, network: "LTE", running: 1, measuringTarget: "1.1.1.1"))
        var changes = 0
        session.willChange = { changes += 1 }
        radio = "CTRadioAccessTechnologyNR" // during the series, which keeps the radio it started on
        now = now.addingTimeInterval(1)
        session.sampleTraffic()
        XCTAssertEqual(changes, 0, "the same result")
        server.endCarrier(with: CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 38, jitter: 6, at: now))
        session.sampleTraffic()
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(session.carrierQuality, CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 38, jitter: 6, at: now, network: "LTE", series: 1))
        session.measureCarrier()
        server.endCarrier(with: CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 30, jitter: 4, at: now))
        session.sampleTraffic()
        XCTAssertEqual(session.carrierQuality.network, "5G", "Measure again reads the radio again")
        address = nil
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(session.carrierQuality, CarrierQuality(), "no server, nothing measured")
    }

    /// The pings go to the DNS server the devices' lookups go to, its first address, so Tether talks
    /// to nothing new. Control D's profile, asked over HTTPS, has no address: nothing is pinged, and
    /// the card says why.
    func testTheCarrierPingsTheDNSServer() {
        dns = .servers(["9.9.9.9", "149.112.112.112"])
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierRunningTarget, "9.9.9.9")
        XCTAssertEqual(session.carrierQuality.measuringTarget, "9.9.9.9")
        XCTAssertFalse(session.carrierQuality.noAddress)
        dns = .doh(URL(string: "https://dns.controld.com/abc123")!)
        session.dnsChanged()
        XCTAssertNil(server.carrierRunningTarget, "the series to Quad9 ends")
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls, ["9.9.9.9"], "nothing to ping")
        XCTAssertTrue(session.carrierQuality.noAddress)
        dns = DNSChoice.defaultUpstream
        session.dnsChanged()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls, ["9.9.9.9", "1.1.1.1"])
        XCTAssertEqual(server.carrierRunningTarget, "1.1.1.1")
        XCTAssertEqual(session.carrierQuality.measuringTarget, "1.1.1.1")
        XCTAssertFalse(session.carrierQuality.noAddress)
        server.endCarrier(with: CarrierQuality(sent: 20, got: 20, ping: 38, jitter: 6, at: now))
        session.sampleTraffic()
        XCTAssertEqual(session.carrierQuality.target, "1.1.1.1", "the result is the running series'")
        XCTAssertEqual(server.probeCarrier("2606:4700:4700::1111"), 0, "refused, as Go does")
        XCTAssertNil(server.carrierRunningTarget)
    }

    /// Settings tells the session the DNS choice may have changed each time it closes. With the same
    /// server, a finished series stays and one in flight goes on: nothing is measured again.
    func testTheSameDNSServerMeasuresNothingAgain() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        session.homeInFront = false // Settings opens while it measures, then closes
        session.homeInFront = true
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls, ["1.1.1.1", "1.1.1.1"])
        session.dnsChanged()
        XCTAssertEqual(server.carrierStops, 1, "the one in flight goes on")
        server.endCarrier(with: CarrierQuality(sent: 20, got: 20, ping: 38, jitter: 6, at: now))
        session.sampleTraffic()
        session.homeInFront = false
        dns = .servers(["1.1.1.1", "1.0.0.1"]) // picked again
        session.dnsChanged()
        session.homeInFront = true
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 2, "a finished series stays")
        XCTAssertEqual(server.carrierStops, 1)
    }

    /// Picking another DNS server measures again, against the new one, and a series still pinging
    /// the old one ends.
    func testPickingAnotherDNSServerMeasuresAgainAgainstIt() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls, ["1.1.1.1"])
        dns = .servers(["9.9.9.9", "149.112.112.112"])
        session.dnsChanged()
        XCTAssertEqual(server.carrierStops, 1, "the old server's series ends")
        XCTAssertEqual(server.probeStops, 0, "the carrier's alone")
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls, ["1.1.1.1", "9.9.9.9"])
    }

    /// The pings went through a VPN when the route to the DNS server's address does, whatever carries
    /// the rest of the internet: a DNS app's tunnel that carries only its resolver carries them, a VPN
    /// that leaves that server out (split tunnelling) doesn't, and one that carries only IPv4 does.
    func testTheCarrierGoesThroughAVPNWhenTheRouteToItsServerDoes() {
        vpnToward = ["1.1.1.1": "utun7"]
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        server.carrierAnswer = CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 38, jitter: 6, at: now)
        session.sampleTraffic()
        XCTAssertTrue(session.carrierQuality.throughVPN, "a DNS app's tunnel, no VPN for the internet")
        vpn = "utun5"
        vpnToward = [:]
        session.checkVPN()
        session.measureCarrier()
        session.sampleTraffic()
        XCTAssertFalse(session.carrierQuality.throughVPN, "a VPN that leaves the DNS server out")
        vpn = nil
        onlyFamily = .ipv4
        vpnToward = ["9.9.9.9": "utun5"]
        dns = .servers(["9.9.9.9", "149.112.112.112"])
        session.checkVPN()
        session.dnsChanged()
        server.carrierAnswer?.target = "9.9.9.9"
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.last, "9.9.9.9")
        XCTAssertTrue(session.carrierQuality.throughVPN, "a VPN that carries only IPv4 carries the IPv4 pings")
    }

    /// The card shows the numbers with what the session knew as their own series started, by the
    /// server's number for it: a later series that leaves no result, stopped or with no ping sent,
    /// leaves them with their network and VPN, and so does one still running. A request while one
    /// runs changes nothing, as Go starts no other. Two results ending in the same second are each
    /// their own.
    func testTheLastNumbersKeepWhatTheirSeriesStartedWith() {
        radio = "CTRadioAccessTechnologyLTE"
        vpnToward = ["1.1.1.1": "utun5"]
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        radio = "CTRadioAccessTechnologyNR"
        vpnToward = [:]
        session.measureCarrier() // Measure again tapped twice: the running series keeps what it started with
        server.endCarrier(with: CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 38, jitter: 6, at: now))
        session.sampleTraffic()
        XCTAssertTrue(session.carrierQuality.throughVPN)
        XCTAssertEqual(session.carrierQuality.network, "LTE")
        session.measureCarrier()
        session.sampleTraffic()
        XCTAssertTrue(session.carrierQuality.measuring)
        XCTAssertEqual(session.carrierQuality.ping, 38, "the last numbers stay while it runs")
        XCTAssertTrue(session.carrierQuality.throughVPN, "with their own VPN, not the running series'")
        XCTAssertEqual(session.carrierQuality.network, "LTE")
        server.endCarrier(with: nil) // it sent nothing, so the last result stays
        session.sampleTraffic()
        XCTAssertTrue(session.carrierQuality.throughVPN, "still the first series' numbers, through the VPN")
        XCTAssertEqual(session.carrierQuality.network, "LTE")
        session.measureCarrier()
        server.endCarrier(with: CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 30, jitter: 4, at: now))
        session.sampleTraffic()
        XCTAssertFalse(session.carrierQuality.throughVPN, "a new result in the same second, without the VPN")
        XCTAssertEqual(session.carrierQuality.network, "5G")
    }

    /// A series that ended just before Tether left the screen, its result not read yet, keeps what it
    /// started with when the next visit starts another before the first read.
    func testAResultReadLateKeepsWhatItsSeriesStartedWith() {
        radio = "CTRadioAccessTechnologyLTE"
        vpnToward = ["1.1.1.1": "utun5"]
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        server.endCarrier(with: CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 38, jitter: 6, at: now))
        session.leftScreen()
        radio = "CTRadioAccessTechnologyNR"
        vpnToward = [:]
        session.cameOnScreen()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 2, "measured again on the visit")
        XCTAssertEqual(session.carrierQuality.ping, 38)
        XCTAssertEqual(session.carrierQuality.network, "LTE", "the numbers' own series, not the one just started")
        XCTAssertTrue(session.carrierQuality.throughVPN)
        XCTAssertEqual(session.carrierQuality.measuringTarget, "1.1.1.1")
        server.endCarrier(with: nil)
        session.sampleTraffic()
        XCTAssertEqual(session.carrierQuality.network, "LTE")
        XCTAssertTrue(session.carrierQuality.throughVPN)
    }

    /// The carrier is measured only while Home is in front: not under a sheet like Settings, or with
    /// a device's screen pushed on it. A series in flight then ends, the carrier's alone, so a
    /// device's link measured on its screen goes on, and Home measures again once it's back. One
    /// that already finished isn't measured again for that.
    func testTheCarrierIsMeasuredOnlyWhileHomeIsInFront() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.homeInFront = false
        session.sampleTraffic()
        session.measureCarrier()
        XCTAssertEqual(server.carrierCalls, [], "Settings or a device's screen over Home")
        session.homeInFront = true
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls, ["1.1.1.1"])
        session.homeInFront = false
        XCTAssertEqual(server.carrierStops, 1, "the series in flight ends")
        XCTAssertEqual(server.probeStops, 0, "a device's link goes on")
        dns = .servers(["9.9.9.9", "149.112.112.112"])
        session.dnsChanged()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls, ["1.1.1.1"], "another DNS server picked in Settings waits for Home")
        session.homeInFront = true
        server.carrierAnswer = CarrierQuality(target: "9.9.9.9", sent: 20, got: 20, ping: 30, jitter: 4, at: now)
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls, ["1.1.1.1", "9.9.9.9"], "measured again with Home back")
        session.homeInFront = false
        XCTAssertEqual(server.carrierStops, 1, "nothing in flight to end")
        session.homeInFront = true
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 2, "a finished series isn't measured again")
    }

    /// A server restart that never stops sharing, a new hotspot address or Start over with new keys,
    /// starts a server with nothing measured: the next sample measures again rather than leave
    /// Not measured yet until the next visit.
    func testTheCarrierIsMeasuredAgainAfterARestart() {
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 1)
        address = "172.20.10.3"
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(server.starts.count, 2, "restarted on the new address")
        XCTAssertEqual(server.carrierCalls.count, 2, "measured again after the address changed")
        session.resetWireGuard()
        session.sampleTraffic()
        XCTAssertEqual(server.starts.count, 3, "restarted with new keys")
        XCTAssertEqual(server.carrierCalls.count, 3, "measured again after Start over")
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 3, "once")
    }

    /// The carrier is measured only while its card shows, where the status card says Sharing: not
    /// with Local Network off. A series in flight ends when the devices are kept out without a VPN or
    /// Local Network goes off, and the next sample after they're back measures again.
    func testTheCarrierIsMeasuredOnlyWhileItsCardShows() {
        var denied = true
        makeSession()
        session.localNetworkDenied = { denied }
        address = hotspot
        session.syncWithHotspot()
        session.sampleTraffic()
        session.measureCarrier()
        XCTAssertEqual(server.carrierCalls.count, 0, "Local Network off: no card")
        denied = false
        session.localNetworkAccessChanged()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 1)
        denied = true
        session.localNetworkAccessChanged()
        XCTAssertEqual(server.carrierStops, 1, "a series in flight ends with the card")
        denied = false
        session.localNetworkAccessChanged()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 2, "measured again once the card is back")
        onlyThroughVPN = true
        session.checkVPN()
        XCTAssertEqual(server.carrierStops, 2, "kept out without a VPN: the series in flight ends")
        onlyThroughVPN = false
        session.checkVPN()
        session.sampleTraffic()
        XCTAssertEqual(server.carrierCalls.count, 3, "measured again once the devices get through")
    }

    /// The card says what the session knew as the series started: whether a VPN carried the internet,
    /// so the numbers include it, and whether the carrier gives this iPhone IPv6 only, which tells no
    /// IPv4 route there from no connection at all.
    func testTheCarrierKnowsAboutAVPNAndAnIPv6OnlyCarrier() {
        vpnToward = ["1.1.1.1": "utun5"]
        makeSession()
        address = hotspot
        session.syncWithHotspot()
        server.carrierAnswer = CarrierQuality(target: "1.1.1.1", noRoute: true, at: now)
        session.sampleTraffic()
        XCTAssertTrue(session.carrierQuality.throughVPN)
        XCTAssertFalse(session.carrierQuality.ipv6Only, "the hotspot is on IPv4: no route is no connection")
        address = nil
        session.syncWithHotspot()
        session.sampleTraffic()
        vpnToward = [:]
        address = "2607:fb91:88a2:e822::a"
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertFalse(session.carrierQuality.throughVPN)
        XCTAssertTrue(session.carrierQuality.ipv6Only, "the hotspot is on IPv6, the carrier gives no IPv4")
    }
}

final class InternetVPNTests: XCTestCase {
    /// The VPN the route to one address goes through, for the carrier's pings (#378): the tunnel that
    /// holds the local address iOS picks toward it. None for cellular or Wi-Fi, with no route, or
    /// when the question failed.
    func testTheVPNTowardOneAddressIsTheTunnelItsRouteLeavesOn() {
        let lines = ["pdp_ip0: 10.180.2.3", "en0: 192.168.1.158", "utun5: 10.2.0.2"]
        let routes: [String: Interfaces.Route] = ["1.1.1.1": .local("10.2.0.2"), "9.9.9.9": .local("10.180.2.3"),
                                                  "8.8.8.8": .local("192.168.1.158"), "4.4.4.4": .none, "1.0.0.1": .unknown]
        let vpn = { (host: String) in Interfaces.vpn(toward: host, addresses: lines, route: { routes[$0]! }) }
        XCTAssertEqual(vpn("1.1.1.1"), "utun5")
        XCTAssertNil(vpn("9.9.9.9"), "cellular")
        XCTAssertNil(vpn("8.8.8.8"), "Wi-Fi")
        XCTAssertNil(vpn("4.4.4.4"), "no route")
        XCTAssertNil(vpn("1.0.0.1"), "nothing known")
    }

    /// The internet's local address is on a tunnel: a VPN carries it. On cellular or Wi-Fi, or a tunnel
    /// that only holds an address (Tailscale without an exit node), no.
    func testAVPNIsTheInterfaceTheInternetsAddressIsOn() {
        let lines = ["pdp_ip0: 10.180.2.3", "en0: 192.168.1.158", "utun5: 10.2.0.2", "utun3: fe80::1%utun3", "ipsec2: 10.9.0.4"]
        XCTAssertEqual(Interfaces.vpn(in: lines, local: ["10.2.0.2"]), "utun5")
        XCTAssertEqual(Interfaces.vpn(in: lines, local: ["10.9.0.4"]), "ipsec2")
        XCTAssertNil(Interfaces.vpn(in: lines, local: ["10.180.2.3"]))
        XCTAssertNil(Interfaces.vpn(in: lines, local: ["192.168.1.158"]))
        XCTAssertNil(Interfaces.vpn(in: lines, local: []))
        XCTAssertEqual(Interfaces.vpn(in: lines, local: ["10.2.0.2", "10.9.0.4"]), "utun5", "both through a tunnel")
    }

    /// IPv4 over cellular and IPv6 through the tunnel, or the other way round: one of them would
    /// leave without the VPN, so it doesn't count. With no route for the other, the one is enough.
    func testAVPNThatCarriesOnlyIPv4OrOnlyIPv6IsNotOne() {
        let lines = ["pdp_ip0: 10.180.2.3", "pdp_ip0: 2607:fb90:1234::5", "utun5: 10.2.0.2", "utun5: fd00::2"]
        XCTAssertNil(Interfaces.vpn(in: lines, local: ["10.180.2.3", "fd00::2"]), "IPv4 leaves over cellular")
        XCTAssertNil(Interfaces.vpn(in: lines, local: ["10.2.0.2", "2607:fb90:1234::5"]), "IPv6 leaves over cellular")
        XCTAssertEqual(Interfaces.vpn(in: lines, local: ["10.2.0.2", "fd00::2"]), "utun5")
        XCTAssertEqual(Interfaces.vpn(in: lines, local: ["fd00::2"]), "utun5", "an iPhone with no IPv4 route")
        XCTAssertNil(Interfaces.vpn(in: lines, local: ["10.2.0.2", "198.51.100.7"]), "an address on no interface")
    }

    /// VPN apps leave the special-purpose ranges out of their tunnel by default (Shadowrocket's TUN
    /// Excluded Routes holds 198.51.100.0/24, for one), so a probe there reads a full tunnel as none.
    /// Every probe is ordinary global unicast, outside the IANA special-purpose registries (RFC 6890
    /// and its updates), and the second of each family is no public resolver's.
    func testTheProbesAreAddressesEveryTunnelCarries() {
        let special = ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
                       "192.0.0.0/24", "192.0.2.0/24", "192.31.196.0/24", "192.52.193.0/24", "192.88.99.0/24",
                       "192.168.0.0/16", "192.175.48.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
                       "224.0.0.0/4", "240.0.0.0/4", "255.255.255.255/32",
                       "::/128", "::1/128", "::ffff:0:0/96", "64:ff9b::/96", "64:ff9b:1::/48", "100::/64",
                       "2001::/23", "2001:db8::/32", "2002::/16", "2620:4f:8000::/48", "3fff::/20",
                       "5f00::/16", "fc00::/7", "fe80::/10", "ff00::/8"]
        let resolvers = ["1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9", "149.112.112.112", "208.67.222.222",
                         "208.67.220.220", "94.140.14.14", "76.76.2.0", "2606:4700:4700::1111", "2606:4700:4700::1001",
                         "2001:4860:4860::8888", "2001:4860:4860::8844", "2620:fe::fe", "2620:fe::9",
                         "2620:119:35::35", "2a10:50c0::ad1:ff", "2606:1a40::"]
        for probe in Interfaces.internetProbes {
            for range in special {
                XCTAssertFalse(Self.address(probe, isIn: range), "\(probe) is in \(range), which tunnels leave out")
            }
        }
        let ipv4 = Interfaces.internetProbes.filter { !$0.contains(":") }
        let ipv6 = Interfaces.internetProbes.filter { $0.contains(":") }
        XCTAssertEqual(ipv4.count, 2)
        XCTAssertEqual(ipv6.count, 2)
        XCTAssertFalse(resolvers.contains(ipv4[1]), "a DNS app's tunnel can carry \(ipv4[1]) alone")
        XCTAssertFalse(resolvers.contains(ipv6[1]), "a DNS app's tunnel can carry \(ipv6[1]) alone")
        XCTAssertTrue(Self.address("198.51.100.1", isIn: "198.51.100.0/24"))
        XCTAssertTrue(Self.address("2001:db8::1", isIn: "2001:db8::/32"))
        XCTAssertFalse(Self.address("2001:db9::1", isIn: "2001:db8::/32"))
    }

    private static func address(_ address: String, isIn range: String) -> Bool {
        let parts = range.split(separator: "/")
        guard let base = bytes(String(parts[0])), let mine = bytes(address), base.count == mine.count,
              let length = Int(parts[1]) else { return false }
        for bit in 0..<length where (base[bit / 8] >> (7 - bit % 8)) & 1 != (mine[bit / 8] >> (7 - bit % 8)) & 1 {
            return false
        }
        return true
    }

    private static func bytes(_ address: String) -> [UInt8]? {
        if address.contains(":") {
            var a = in6_addr()
            guard inet_pton(AF_INET6, address, &a) == 1 else { return nil }
            return withUnsafeBytes(of: &a) { Array($0) }
        }
        var a = in_addr()
        guard inet_pton(AF_INET, address, &a) == 1 else { return nil }
        return withUnsafeBytes(of: &a) { Array($0) }
    }

    /// A question that failed says nothing, so it isn't a VPN. No route for one family is an answer:
    /// the other decides.
    func testARouteNothingIsKnownAboutIsNotAVPN() {
        let lines = ["pdp_ip0: 2607:fb90:1234::5", "utun5: 10.2.0.2", "utun5: fd00::2"]
        XCTAssertEqual(Interfaces.vpn(in: lines, routes: [.local("10.2.0.2"), .local("fd00::2")]), "utun5")
        XCTAssertEqual(Interfaces.vpn(in: lines, routes: [.local("10.2.0.2"), .none]), "utun5")
        XCTAssertNil(Interfaces.vpn(in: lines, routes: [.local("10.2.0.2"), .unknown]))
        XCTAssertNil(Interfaces.vpn(in: lines, routes: [.none, .none]), "no internet at all")
        XCTAssertNil(Interfaces.vpn(in: lines, routes: []))
        XCTAssertTrue(Interfaces.Route.local("10.2.0.2").isIPv4)
        XCTAssertFalse(Interfaces.Route.local("fd00::2").isIPv4)
        XCTAssertFalse(Interfaces.Route.none.isIPv4)
    }

    /// A VPN's inner address can be the same as one the carrier gave: then it isn't known which the
    /// traffic leaves from.
    func testAnAddressAlsoOnCellularIsNotAVPN() {
        let lines = ["utun5: 10.180.2.3", "pdp_ip0: 10.180.2.3"]
        XCTAssertNil(Interfaces.vpn(in: lines, local: ["10.180.2.3"]))
    }

    /// An IPv6-only carrier with no CLAT, and a VPN that carries 2000::/3: every IPv6 address, but not
    /// the well-known NAT64 prefix. The carrier's own NAT64 prefix is inside 2000::/3, so the devices'
    /// IPv4 traffic goes through the VPN too, and the probe has to be in that prefix to see it.
    func testTheNAT64ProbeIsInThePrefixTheServerUses() {
        let lines = ["pdp_ip0: 2607:fb90:1234::5", "utun5: fd00::2"]
        var probed: [String] = []
        let route: (String) -> Interfaces.Route = { host in
            probed.append(host)
            if !host.contains(":") { return .none } // no IPv4 route
            return host.hasPrefix("2") ? .local("fd00::2") : .local("2607:fb90:1234::5") // 2000::/3 through the VPN
        }
        XCTAssertEqual(Interfaces.internetVPN(nat64: { "2607:7700:0:1d::/96" }, addresses: lines, route: route), "utun5")
        XCTAssertEqual(probed.last, "2607:7700:0:1d::101:101")
        XCTAssertNil(Interfaces.internetVPN(nat64: { "64:ff9b::/96" }, addresses: lines, route: route),
                     "the carrier has no prefix of its own, so IPv4 leaves over cellular")
        XCTAssertNil(Interfaces.internetVPN(nat64: { nil }, addresses: lines, route: route), "no server yet: the well-known prefix")
        XCTAssertEqual(probed.last, "64:ff9b::101:101")
        XCTAssertNil(Interfaces.internetVPN(nat64: { "" }, addresses: lines, route: route), "still looked up, so nothing is known")
        XCTAssertNil(Interfaces.internetVPN(nat64: { "2607:7700::/64" }, addresses: lines, route: route), "not a /96")
    }

    /// With an IPv4 route, nothing goes through a NAT64, and the server isn't asked for its prefix.
    func testWithAnIPv4RouteTheNAT64IsNotProbed() {
        let lines = ["pdp_ip0: 10.180.2.3", "utun5: 10.2.0.2", "utun5: fd00::2"]
        let route: (String) -> Interfaces.Route = { $0.contains(":") ? .local("fd00::2") : .local("10.2.0.2") }
        XCTAssertEqual(Interfaces.internetVPN(nat64: { XCTFail("asked for the prefix"); return nil }, addresses: lines, route: route), "utun5")
    }

    func testTheNAT64ProbeIsOnePointOnePointOnePointOneBehindThePrefix() {
        XCTAssertEqual(Interfaces.nat64Probe(prefix: "64:ff9b::/96"), "64:ff9b::101:101")
        XCTAssertEqual(Interfaces.nat64Probe(prefix: "2001:db8:64::/96"), "2001:db8:64::101:101")
        XCTAssertEqual(Interfaces.nat64Probe(prefix: nil), "64:ff9b::101:101")
        XCTAssertNil(Interfaces.nat64Probe(prefix: ""))
        XCTAssertNil(Interfaces.nat64Probe(prefix: "64:ff9b::"))
        XCTAssertNil(Interfaces.nat64Probe(prefix: "10.0.0.0/96"))
    }

    /// Tailscale without an exit node holds its tailnet address on a utun interface, but the internet
    /// still goes out over cellular, so it isn't a VPN here. With an exit node it is.
    func testTailscaleWithoutAnExitNodeIsNotAVPN() {
        let lines = ["pdp_ip0: 10.180.2.3", "pdp_ip0: 2607:fb90:1234::5", "utun4: 100.101.102.103", "utun4: fd7a:115c:a1e0::1"]
        XCTAssertNil(Interfaces.vpn(in: lines, local: ["10.180.2.3", "2607:fb90:1234::5"]))
        XCTAssertEqual(Interfaces.vpn(in: lines, local: ["100.101.102.103", "fd7a:115c:a1e0::1"]), "utun4", "with an exit node")
    }
}

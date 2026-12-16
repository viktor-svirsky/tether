import XCTest
@testable import TetherCore

/// The speed graph on a device's screen (#382): that device's speeds alone, read with the main
/// graph's every second, only while its screen is open, and empty again once it isn't connected.
@MainActor
final class DeviceSpeedTests: XCTestCase {
    private let hotspot = "172.20.10.1"
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var address: String? = "172.20.10.1"
    private var onlyThroughVPN = false
    private var server: FakeServer!
    private var session: HotspotSession!
    private let usageDefaults: UserDefaults = {
        let d = UserDefaults(suiteName: "DeviceSpeedTests")!
        d.removePersistentDomain(forName: "DeviceSpeedTests")
        return d
    }()

    private var ipad: WireGuardSetup.Peer!
    private var pc: WireGuardSetup.Peer!
    private var samples: [SpeedSample] { session.deviceSpeed.history.samples }

    /// Sharing, with the iPad and the Windows PC both connected.
    override func setUp() async throws {
        try await super.setUp()
        usageDefaults.removePersistentDomain(forName: "DeviceSpeedTests")
        var setup = WireGuardSetup.new()
        ipad = setup.addPeer(name: "iPad")
        pc = setup.addPeer(name: "Windows PC")
        let secrets = FlakySecrets()
        secrets.data = try? JSONEncoder().encode(setup)
        server = FakeServer()
        session = HotspotSession(devices: WireGuardDevices(secrets: secrets), server: server, keepAlive: FakeSound(), page: FakePage(),
                                 sceneActive: true, hotspotAddress: { [unowned self] in address }, usageDefaults: usageDefaults,
                                 now: { [unowned self] in now },
                                 onlyThroughVPN: { [unowned self] in onlyThroughVPN })
        session.syncWithHotspot()
        server.connected = [ipad.address, pc.address]
    }

    /// One second on: the iPad sent and got `ipad` bytes, the Windows PC `pc`, then the 1 s sampler reads.
    private func second(ipad: (up: UInt64, down: UInt64) = (125, 250), pc: (up: UInt64, down: UInt64) = (1000, 5000)) {
        now = now.addingTimeInterval(1)
        server.peerTraffic[self.ipad.address, default: TrafficTotals()] += TrafficTotals(bytesUp: ipad.up, bytesDown: ipad.down)
        server.peerTraffic[self.pc.address, default: TrafficTotals()] += TrafficTotals(bytesUp: pc.up, bytesDown: pc.down)
        server.totals += TrafficTotals(bytesUp: ipad.up + pc.up, bytesDown: ipad.down + pc.down)
        session.sampleTraffic()
    }

    func testOnlyTheOpenDevicesSpeedsAreGraphed() {
        session.sampleTraffic()
        session.deviceSpeed.watch(ipad.id)
        session.sampleTraffic()
        XCTAssertTrue(samples.isEmpty, "the first read is the baseline, not a speed")
        for _ in 1...3 { second() }
        XCTAssertEqual(samples.count, 3)
        XCTAssertTrue(samples.allSatisfy { $0.up == 1000 && $0.down == 2000 }, "the iPad's alone: \(samples)")
        XCTAssertEqual(session.speedHistory.samples.last?.down, 42_000, "the main graph still has every device")
    }

    func testItKeepsThirtySecondsLikeTheMainGraph() {
        session.deviceSpeed.watch(ipad.id)
        session.sampleTraffic()
        for _ in 1...45 { second() }
        XCTAssertEqual(samples.count, 31)
        XCTAssertEqual(samples.first?.at, start.addingTimeInterval(15))
        second(ipad: (0, 0))
        XCTAssertEqual(samples.last?.down, 0, "an idle second is a reading too, so the line moves on")
    }

    func testNothingIsReadWithNoDeviceScreenOpen() {
        session.sampleTraffic()
        for _ in 1...3 { second() }
        XCTAssertNil(session.deviceSpeed.watched)
        XCTAssertTrue(samples.isEmpty)
    }

    func testClosingTheScreenEmptiesTheGraphAndOpeningItStartsAfresh() {
        session.deviceSpeed.watch(ipad.id)
        session.sampleTraffic()
        second()
        XCTAssertEqual(samples.count, 1)
        session.deviceSpeed.stopWatching(ipad.id)
        XCTAssertTrue(samples.isEmpty)
        second()
        XCTAssertTrue(samples.isEmpty, "not read while closed")
        session.deviceSpeed.watch(ipad.id)
        second()
        XCTAssertTrue(samples.isEmpty, "a new baseline, not the time it was closed averaged in")
        second()
        XCTAssertEqual(samples.map(\.down), [2000])
    }

    func testAnotherDevicesScreenStartsItsOwnGraph() {
        session.deviceSpeed.watch(ipad.id)
        session.sampleTraffic()
        second()
        session.deviceSpeed.watch(pc.id)
        XCTAssertTrue(samples.isEmpty)
        // The iPad's screen goes after the PC's opened: that doesn't stop the PC's.
        session.deviceSpeed.stopWatching(ipad.id)
        XCTAssertEqual(session.deviceSpeed.watched, pc.id)
        second()
        second()
        XCTAssertEqual(samples.map(\.down), [40_000])
    }

    /// Its screen opened again before the old one went: the old one going leaves the new one's graph.
    func testTheSameDevicesOldScreenGoingKeepsTheNewOnesGraph() {
        session.deviceSpeed.watch(ipad.id)
        session.deviceSpeed.watch(ipad.id)
        session.sampleTraffic()
        second()
        session.deviceSpeed.stopWatching(ipad.id)
        XCTAssertEqual(session.deviceSpeed.watched, ipad.id)
        XCTAssertEqual(samples.count, 1)
        second()
        XCTAssertEqual(samples.count, 2)
        session.deviceSpeed.stopWatching(ipad.id)
        XCTAssertNil(session.deviceSpeed.watched)
        XCTAssertTrue(samples.isEmpty)
    }

    /// A demo reads the iPad as if its screen had been open: opening and closing that screen empties it.
    func testADemosGraphGoesWithTheFirstScreenThatCloses() {
        session.deviceSpeed.readAsIfOpen(ipad.id)
        session.sampleTraffic()
        second()
        XCTAssertEqual(samples.count, 1)
        session.deviceSpeed.watch(ipad.id)
        XCTAssertEqual(samples.count, 1, "its screen opens on the graph so far")
        session.deviceSpeed.stopWatching(ipad.id)
        XCTAssertNil(session.deviceSpeed.watched)
        XCTAssertTrue(samples.isEmpty)
    }

    func testTheGraphEmptiesWhileTheDeviceIsntConnected() {
        session.deviceSpeed.watch(ipad.id)
        session.sampleTraffic()
        second()
        server.connected = [pc.address]
        second()
        XCTAssertTrue(samples.isEmpty, "not connected, so no graph")
        server.connected = [ipad.address, pc.address]
        second()
        XCTAssertTrue(samples.isEmpty, "back, from a new baseline")
        second()
        XCTAssertEqual(samples.count, 1)
    }

    func testAPausedOrKeptOutDeviceHasNoGraph() {
        session.deviceSpeed.watch(ipad.id)
        session.sampleTraffic()
        second()
        session.pauseWireGuardDevice(ipad.id, for: .untilResumed)
        second()
        XCTAssertTrue(samples.isEmpty, "paused")
        session.resumeWireGuardDevice(ipad.id)
        second()
        second()
        XCTAssertEqual(samples.count, 1)
        onlyThroughVPN = true
        session.checkVPN()
        second()
        XCTAssertTrue(samples.isEmpty, "kept out without a VPN")
    }

    func testLeavingTheAppOrTheHotspotGoingEmptiesTheGraph() {
        session.deviceSpeed.watch(ipad.id)
        session.sampleTraffic()
        second()
        session.leftScreen()
        XCTAssertTrue(samples.isEmpty)
        now = now.addingTimeInterval(600)
        session.cameOnScreen()
        session.sampleTraffic()
        XCTAssertTrue(samples.isEmpty, "back on screen, a new baseline")
        second()
        XCTAssertEqual(samples.count, 1, "its screen is still open")
        address = "172.20.10.3"
        session.syncWithHotspot()
        XCTAssertTrue(samples.isEmpty, "a new hotspot address restarts the server")
        session.sampleTraffic()
        second()
        address = nil
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertTrue(samples.isEmpty, "hotspot off")
    }

    func testTheProxyScreenGraphsTheProxy() throws {
        XCTAssertTrue(session.setProxy(on: true))
        let proxy = try XCTUnwrap(session.proxy)
        session.deviceSpeed.watch(proxy.id)
        session.sampleTraffic()
        for _ in 1...2 {
            server.proxyTraffic += TrafficTotals(bytesUp: 500, bytesDown: 10_000)
            second()
        }
        XCTAssertEqual(samples.map(\.down), [80_000, 80_000], "the proxy's alone")
        XCTAssertEqual(samples.map(\.up), [4000, 4000])
        session.pauseWireGuardDevice(proxy.id, for: .untilResumed)
        second()
        XCTAssertTrue(samples.isEmpty, "paused")
    }

    /// Only the graph watches its history: opening, closing and reading publish nothing more on the
    /// session than a second without it, so the rest of the screen isn't redrawn for it (#166).
    func testTheGraphPublishesNothingOnTheSession() {
        session.sampleTraffic()
        second() // the main speeds settle
        var announced = 0
        session.willChange = { announced += 1 }
        second()
        let withoutIt = announced
        announced = 0
        session.deviceSpeed.watch(ipad.id)
        second()
        second()
        session.deviceSpeed.stopWatching(ipad.id)
        XCTAssertEqual(announced, 2 * withoutIt)
    }
}

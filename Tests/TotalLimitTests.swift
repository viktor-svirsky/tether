import XCTest
@testable import TetherCore

/// The monthly limit for everything through Tether (#512): told at 90%, everything blocked at it
/// until the count resets or it's lifted, with each device's own pause, schedule and limit kept.
@MainActor
final class TotalLimitTests: XCTestCase {
    private let hotspot = "172.20.10.1"
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()
    private var now = Date()
    private var hotspotOff = false
    private var resetDay = ResetDay.default
    private var idleAfter = IdleStop.After.never
    private var vpn: String? = "utun1"
    private var onlyThroughVPN = false
    private var server: FakeServer!
    private var secrets: FlakySecrets!
    private var devices: WireGuardDevices!
    private var session: HotspotSession!
    private var history: UsageHistoryStore!
    private let usageDefaults = UserDefaults(suiteName: "TotalLimitTests")!

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    /// Nothing saved yet, on 10 November.
    private func fresh() {
        now = date(2026, 11, 10)
        usageDefaults.removePersistentDomain(forName: "TotalLimitTests")
        secrets = FlakySecrets()
        history = UsageHistoryStore(url: nil)
    }

    /// A launch over what the Keychain, the usage and the history hold now.
    private func launch() {
        server = FakeServer()
        devices = WireGuardDevices(secrets: secrets)
        session = HotspotSession(devices: devices, server: server, keepAlive: FakeSound(), page: FakePage(),
                                 sceneActive: true, hotspotAddress: { [unowned self] in hotspotOff ? nil : hotspot },
                                 idleStopAfter: { [unowned self] in idleAfter },
                                 usageDefaults: usageDefaults, usageHistory: history, settingsDefaults: nil, calendar: calendar,
                                 now: { [unowned self] in now }, resetDay: { [unowned self] in resetDay },
                                 internetVPN: { [unowned self] in Interfaces.Reading(vpn: vpn) },
                                 onlyThroughVPN: { [unowned self] in onlyThroughVPN })
        session.syncWithHotspot()
    }

    /// A session with one listed device, iPad, connected, on 10 November.
    private func iPad() throws -> WireGuardSetup.Peer {
        fresh()
        launch()
        let ipad = try add("iPad")
        server.connected = [ipad.address]
        session.sampleTraffic()
        return ipad
    }

    private func add(_ name: String) throws -> WireGuardSetup.Peer {
        var peer = try XCTUnwrap(devices.connectReady())
        session.renameWireGuardDevice(peer.id, to: name)
        peer.name = name
        return peer
    }

    /// All traffic through Tether since the launch is `bytes`, read now.
    private func used(_ bytes: UInt64) {
        server.totals = TrafficTotals(bytesUp: 0, bytesDown: bytes)
        session.sampleTraffic()
    }

    /// The pause the server has a device with, by its latest setup.
    private func sent(_ peer: WireGuardSetup.Peer) -> WireGuardSetup.Pause? {
        server.lastSetup?.serverPeers.first { $0.id == peer.id }?.paused
    }

    private func everyoneIsKeptOut(_ setup: WireGuardSetup?, file: StaticString = #filePath, line: UInt = #line) {
        guard let setup else { return XCTFail("nothing sent", file: file, line: line) }
        XCTAssertFalse(setup.serverPeers.isEmpty, file: file, line: line)
        XCTAssertTrue(setup.serverPeers.allSatisfy { $0.paused != nil }, "every device and the ready one", file: file, line: line)
        if let proxy = setup.proxy { XCTAssertNotNil(proxy.paused, "the proxy", file: file, line: line) }
    }

    private var saved: WireGuardSetup { WireGuardDevices(secrets: secrets).setup }

    private func savedPause(_ peer: WireGuardSetup.Peer) -> WireGuardSetup.Pause? {
        saved.peers.first { $0.id == peer.id }?.paused
    }

    private var told: [LimitAlert.Kind] { session.limitAlerts.filter { $0.device == nil }.map(\.kind) }

    private var total: UInt64 { session.totalUsage.thisMonth.total }

    private func lift(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(session.liftTotalLimit(try XCTUnwrap(session.totalLimit), in: session.totalPeriod), file: file, line: line)
    }

    // MARK: Told and blocked

    func testToldAt90PercentAndEverythingBlockedAtTheLimit() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertEqual(session.totalLimit, 1_000)
        let keychain = secrets.data
        used(899)
        XCTAssertEqual(told, [])
        used(900)
        XCTAssertEqual(told, [.near])
        XCTAssertFalse(session.totalBlocked)
        XCTAssertNil(sent(ipad))
        used(999)
        used(1_000)
        XCTAssertTrue(session.totalBlocked)
        XCTAssertEqual(told, [.near, .reached])
        everyoneIsKeptOut(server.lastSetup)
        used(1_200)
        XCTAssertEqual(told, [.near, .reached], "each once")
        XCTAssertEqual(secrets.data, keychain, "nothing saved is paused")
        XCTAssertNil(session.wireGuardPeers.first?.paused)
    }

    func testAJumpPastBothTellsOnlyThatItsReached() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(5_000)
        XCTAssertTrue(session.totalBlocked)
        XCTAssertEqual(told, [.reached])
    }

    /// Set below what's used already, it blocks at once.
    func testSettingTheLimitCountsAtOnce() throws {
        let ipad = try iPad()
        used(2_000)
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertTrue(session.totalBlocked)
        XCTAssertNotNil(sent(ipad))
        XCTAssertTrue(session.setTotalLimit(5_000))
        XCTAssertFalse(session.totalBlocked)
        XCTAssertNil(sent(ipad))
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertTrue(session.setTotalLimit(nil))
        XCTAssertFalse(session.totalBlocked)
        XCTAssertNil(sent(ipad))
        XCTAssertNil(saved.totalLimit)
    }

    /// The same amount again changes nothing, so a lift holds. Another amount starts over.
    func testTheSameAmountKeepsALiftAndAnotherStartsOver() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        try lift()
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertTrue(session.totalLifted)
        XCTAssertFalse(session.totalBlocked)
        XCTAssertTrue(session.setTotalLimit(900))
        XCTAssertFalse(session.totalLifted)
        XCTAssertTrue(session.totalBlocked)
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertTrue(session.totalBlocked, "the old lift is gone")
        try lift()
        XCTAssertTrue(session.setTotalLimit(5_000), "far from it, so nothing marked over the lift")
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertTrue(session.totalBlocked)
    }

    func testALimitThatCantBeSavedKeepsTheOneBeforeAndItsLift() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        try lift()
        secrets.savesFail = true
        XCTAssertFalse(session.setTotalLimit(500))
        XCTAssertEqual(session.totalLimit, 1_000)
        XCTAssertTrue(session.totalLifted)
        XCTAssertFalse(session.totalBlocked)
    }

    /// The block needs nothing saved in the Keychain, unlike a device's pause.
    func testTheTotalBlocksWhenAPauseCantBeSaved() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertTrue(session.setLimit(ipad.id, 500))
        secrets.savesFail = true
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 2_000)]
        used(2_000)
        XCTAssertNil(savedPause(ipad))
        XCTAssertTrue(session.totalBlocked)
        everyoneIsKeptOut(server.lastSetup)
        secrets.savesFail = false
        session.sampleTraffic()
        XCTAssertEqual(savedPause(ipad), .atLimit)
        everyoneIsKeptOut(server.lastSetup)
    }

    // MARK: Lifted

    /// A manual pause, a timed one, a schedule and a device's own limit all stay after a lift, and
    /// only the device with none of them gets through.
    func testALiftKeepsEachDevicesOwnPause() throws {
        let ipad = try iPad()
        let phone = try add("Phone"), mac = try add("Mac"), tv = try add("TV"), free = try add("Free")
        session.pauseWireGuardDevice(ipad.id)
        session.pauseWireGuardDevice(phone.id, for: .hour)
        XCTAssertTrue(session.setSchedule(mac.id, WireGuardSetup.Schedule(days: Set(1...7), start: 11 * 60, end: 14 * 60)))
        XCTAssertTrue(session.setLimit(tv.id, 100))
        XCTAssertTrue(session.setTotalLimit(1_000))
        server.peerTraffic = [tv.address: TrafficTotals(bytesUp: 0, bytesDown: 200)]
        used(1_000)
        everyoneIsKeptOut(server.lastSetup)
        XCTAssertNil(savedPause(free))
        let before = saved
        try lift()
        XCTAssertFalse(session.totalBlocked)
        XCTAssertEqual(saved, before, "the lift saves no pause nor lifts one")
        XCTAssertEqual(sent(ipad), .byYou)
        XCTAssertEqual(sent(phone), .until(now.addingTimeInterval(3_600)))
        XCTAssertEqual(sent(mac), .until(date(2026, 11, 10, 14)))
        XCTAssertEqual(sent(tv), .atLimit)
        XCTAssertNil(sent(free))
        now = date(2026, 11, 10, 15)
        session.sampleTraffic()
        XCTAssertNil(sent(phone), "its time is up")
        XCTAssertNil(sent(mac), "the window is over")
        XCTAssertEqual(sent(ipad), .byYou)
        XCTAssertEqual(sent(tv), .atLimit)
    }

    /// Ends of the device's own rules under the block are followed, and it stays blocked.
    func testAPauseThatEndsOrIsResumedUnderTheBlockStaysBlocked() throws {
        let ipad = try iPad()
        let phone = try add("Phone")
        session.pauseWireGuardDevice(ipad.id, for: .halfHour)
        session.pauseWireGuardDevice(phone.id)
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        now += 3_600
        session.sampleTraffic()
        XCTAssertNil(savedPause(ipad))
        session.resumeWireGuardDevice(phone.id)
        XCTAssertNil(savedPause(phone))
        XCTAssertTrue(session.totalBlocked)
        XCTAssertNotNil(sent(ipad))
        XCTAssertNotNil(sent(phone))
    }

    /// Lifted, it asks for nothing more until the count resets.
    func testALiftHoldsUntilTheReset() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        try lift()
        used(5_000)
        XCTAssertFalse(session.totalBlocked)
        XCTAssertNil(sent(ipad))
        XCTAssertEqual(told, [.reached])
        now = date(2026, 12, 2)
        session.sampleTraffic()
        XCTAssertFalse(session.totalLifted)
        used(5_900)
        XCTAssertEqual(told, [.reached, .near])
        used(6_000)
        XCTAssertTrue(session.totalBlocked, "a new period, the limit again")
    }

    /// iOS can kill Tether at any time, so what was told and lifted is saved at once.
    func testWhatWasToldAndLiftedHoldsAfterAKill() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertFalse(session.totalLifted)
        used(1_000)
        launch()
        session.sampleTraffic()
        XCTAssertTrue(session.totalBlocked)
        XCTAssertEqual(told, [], "told before")
        try lift()
        launch()
        session.sampleTraffic()
        XCTAssertTrue(session.totalLifted)
        XCTAssertFalse(session.totalBlocked)
        XCTAssertTrue(session.setTotalLimit(nil))
        XCTAssertFalse(session.totalLifted, "no limit")
    }

    /// So is the total's new period, with nothing used in it yet: a clock set back after a kill
    /// revives no lift either.
    func testANewPeriodHoldsAfterAKill() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        try lift()
        now = date(2026, 12, 2)
        session.sampleTraffic()
        launch()
        now = date(2026, 11, 30)
        session.sampleTraffic()
        XCTAssertFalse(session.totalLifted)
        XCTAssertEqual(session.totalPeriod.end, date(2027, 1, 1, 0))
        used(1_000)
        let alert = try XCTUnwrap(session.limitAlerts.last)
        XCTAssertNil(alert.device)
        XCTAssertFalse(alert.proxy)
        XCTAssertEqual(alert.period, session.totalPeriod, "the total's own, not the clock's")
        XCTAssertNotEqual(alert.period, session.period)
    }

    func testADevicesOwnAlertIsNotTheProxys() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertTrue(session.setLimit(ipad.id, 1_000))
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 1_000)]
        session.sampleTraffic()
        XCTAssertEqual(session.limitAlerts.map(\.device), [ipad.id])
        XCTAssertEqual(session.limitAlerts.map(\.proxy), [false])
    }

    /// Off and on again under the block, the schedule still knows its own pause, and lets go of it.
    func testTheProxysSchedulePauseStaysItsOwnWhenTurnedOnBlocked() throws {
        _ = try iPad()
        XCTAssertTrue(session.setProxy(on: true))
        let proxy = try XCTUnwrap(devices.setup.proxy?.id)
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertTrue(session.setSchedule(proxy, WireGuardSetup.Schedule(days: Set(1...7), start: 11 * 60, end: 17 * 60)))
        XCTAssertEqual(devices.setup.proxy?.paused, .until(date(2026, 11, 10, 17)))
        used(1_000)
        XCTAssertTrue(session.totalBlocked)
        XCTAssertTrue(session.setProxy(on: false))
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertEqual(devices.setup.proxy?.paused, .until(date(2026, 11, 10, 17)))
        XCTAssertTrue(session.setSchedule(proxy, nil))
        XCTAssertNil(devices.setup.proxy?.paused, "its schedule's pause goes with it")
        XCTAssertTrue(session.liftTotalLimit(1_000, in: session.totalPeriod))
        XCTAssertEqual(server.lastSetup?.proxy?.paused, nil)
    }

    func testALiftNeedsTheLimitAndThePeriodAskedAbout() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertFalse(session.liftTotalLimit(1_000, in: session.totalPeriod), "nothing blocked")
        used(1_000)
        let asked = session.totalPeriod
        XCTAssertFalse(session.liftTotalLimit(2_000, in: asked), "another limit")
        now = date(2026, 11, 20)
        resetDay = ResetDay(15)!
        XCTAssertFalse(session.liftTotalLimit(1_000, in: asked), "another period")
        XCTAssertTrue(session.totalBlocked)
        XCTAssertTrue(session.liftTotalLimit(1_000, in: session.totalPeriod))
        XCTAssertFalse(session.liftTotalLimit(1_000, in: session.totalPeriod), "lifted already")
    }

    /// Just after a reset, before any read saw it, the card still offers the lift: it lifts nothing of
    /// the new period, and what blocked is gone.
    func testALiftRightAfterTheResetLiftsNothing() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        now = date(2026, 12, 1)
        XCTAssertTrue(session.totalBlocked, "nothing looked yet")
        XCTAssertFalse(session.liftTotalLimit(1_000, in: session.totalPeriod))
        XCTAssertFalse(session.totalLifted)
        XCTAssertFalse(session.totalBlocked)
        XCTAssertNil(sent(ipad))
        used(2_000)
        XCTAssertTrue(session.totalBlocked, "the new period's own limit")
    }

    /// The restore's own start is what the server was last given, so a lift right after it opens it
    /// even when the setup reads as it did before the restore.
    func testALiftRightAfterARestoreOpensTheServer() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(500)
        let backup = try XCTUnwrap(session.backupSetup)
        secrets.whileSaving = { [unowned self] in server.totals = TrafficTotals(bytesUp: 0, bytesDown: 1_000) }
        XCTAssertTrue(session.restoreWireGuard(backup))
        secrets.whileSaving = {}
        everyoneIsKeptOut(server.lastSetup)
        try lift()
        XCTAssertNil(sent(ipad))
    }

    // MARK: New devices and the proxy

    func testADeviceAddedWhileBlockedStaysBlocked() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        everyoneIsKeptOut(server.lastSetup)
        XCTAssertTrue(server.lastSetup?.serverPeers.contains { $0.id == ready.id } == true, "the code still claims")
        server.connected.insert(ready.address)
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.count, 2, "claimed")
        XCTAssertNil(saved.peers.last?.paused)
        everyoneIsKeptOut(server.lastSetup)
    }

    func testTheProxyTurnedOnWhileBlockedStaysBlockedAndLiftsNothing() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertTrue(session.totalBlocked)
        XCTAssertNil(saved.proxy?.paused)
        everyoneIsKeptOut(server.lastSetup)
        XCTAssertNotNil(server.lastSetup?.proxy?.paused)
        try lift()
        XCTAssertNil(server.lastSetup?.proxy?.paused)
    }

    /// Just after a reset, before any read saw it, nothing blocks any more: on again resumes it.
    func testTurningTheProxyOnRightAfterTheResetResumesIt() throws {
        _ = try iPad()
        XCTAssertTrue(session.setProxy(on: true))
        session.pauseWireGuardDevice(try XCTUnwrap(session.proxy?.id))
        XCTAssertTrue(session.setProxy(on: false))
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        now = date(2026, 12, 1)
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertNil(saved.proxy?.paused)
        XCTAssertNil(server.lastSetup?.proxy?.paused)
    }

    /// Turning it on resumes a pause by you, but not under the block, which a lift mustn't undo.
    func testTurningTheProxyOnUnderTheBlockKeepsItsOwnPause() throws {
        _ = try iPad()
        XCTAssertTrue(session.setProxy(on: true))
        session.pauseWireGuardDevice(try XCTUnwrap(session.proxy?.id))
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertEqual(saved.proxy?.paused, .byYou)
        XCTAssertTrue(session.setProxy(on: false))
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertEqual(saved.proxy?.paused, .byYou)
        try lift()
        XCTAssertEqual(server.lastSetup?.proxy?.paused, .byYou)
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertNil(saved.proxy?.paused, "with nothing blocked, on again resumes it")
    }

    // MARK: Starts

    /// Saved at the crossing, so the next launch blocks from its first start, and doesn't tell again.
    func testAfterARelaunchTheFirstStartIsBlocked() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(500)
        used(1_000)
        launch()
        everyoneIsKeptOut(server.setups.first)
        XCTAssertTrue(server.setups.allSatisfy { $0.serverPeers.allSatisfy { $0.paused != nil } })
        XCTAssertTrue(session.totalBlocked)
        XCTAssertEqual(told, [])
        XCTAssertEqual(total, 1_000)
    }

    func testOnceTheKeychainUnlocksTheFirstStartIsBlocked() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        secrets.failing = true
        launch()
        XCTAssertEqual(server.starts, [])
        secrets.failing = false
        session.syncWithHotspot()
        XCTAssertEqual(server.starts.count, 1)
        everyoneIsKeptOut(server.setups.first)
        XCTAssertTrue(session.totalBlocked)
    }

    func testAServerThatStartsAgainIsBlockedTooAndCountsNothingTwice() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(600)
        hotspotOff = true
        session.syncWithHotspot()
        hotspotOff = false
        session.syncWithHotspot()
        session.sampleTraffic()
        XCTAssertEqual(total, 600)
        used(1_000)
        XCTAssertEqual(total, 1_000)
        hotspotOff = true
        session.syncWithHotspot()
        hotspotOff = false
        session.syncWithHotspot()
        everyoneIsKeptOut(server.setups.last)
    }

    /// What the last read on stop brings counts, and blocks.
    func testWhatsCountedAsSharingStopsBlocks() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        server.totals = TrafficTotals(bytesUp: 0, bytesDown: 1_000)
        hotspotOff = true
        session.syncWithHotspot()
        XCTAssertTrue(session.totalBlocked)
        XCTAssertEqual(told, [.reached])
    }

    func testAVPNComingAndGoingDoesntLiftTheTotal() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        onlyThroughVPN = true
        vpn = nil
        session.checkVPN()
        XCTAssertNotNil(sent(ipad))
        vpn = "utun1"
        session.checkVPN()
        XCTAssertNotNil(sent(ipad))
        try lift()
        XCTAssertNil(sent(ipad))
        vpn = nil
        session.checkVPN()
        XCTAssertNotNil(sent(ipad), "the VPN's own block stays")
    }

    // MARK: The reset

    func testTheResetEndsTheBlock() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        now = date(2026, 11, 30)
        session.watch()
        XCTAssertTrue(session.totalBlocked)
        now = date(2026, 12, 1, 0)
        session.watch()
        XCTAssertFalse(session.totalBlocked)
        XCTAssertNil(sent(ipad))
        XCTAssertEqual(total, 0)
    }

    func testTheResetEndsTheBlockWithTheHotspotOff() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        hotspotOff = true
        session.syncWithHotspot()
        now = date(2026, 12, 1)
        session.watch()
        XCTAssertFalse(session.totalBlocked)
        hotspotOff = false
        session.syncWithHotspot()
        XCTAssertNil(server.setups.last?.peers.first?.paused)
    }

    /// Not only at the watcher's next round: a change made first mustn't send the old block.
    func testAChangeRightAfterTheResetKeepsNobodyOut() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        now = date(2026, 12, 1)
        session.openAddWindow()
        XCTAssertNil(sent(ipad))
        XCTAssertFalse(session.totalBlocked)
    }

    func testAResetDayPickedAfterThePeriodEndedEndsTheBlockAtOnce() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        now = date(2026, 12, 2)
        session.resetDayChanged()
        XCTAssertFalse(session.totalBlocked)
        XCTAssertNil(sent(ipad))
    }

    func testBlockedFromALaunchWithTheHotspotOff() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        hotspotOff = true
        launch()
        XCTAssertEqual(server.starts, [])
        XCTAssertTrue(session.totalBlocked)
    }

    func testANewResetDayKeepsTheBlockToItsDate() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        now = date(2026, 11, 20)
        resetDay = ResetDay(15)!
        session.resetDayChanged()
        now = date(2026, 12, 1)
        session.watch()
        XCTAssertTrue(session.totalBlocked, "not on the 1st")
        XCTAssertEqual(total, 1_000)
        now = date(2026, 12, 15)
        session.watch()
        XCTAssertFalse(session.totalBlocked)
    }

    /// Back across a reset, the count and the block stay the later period's: no lift from before
    /// comes back.
    func testAClockSetBackRevivesNoLift() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        try lift()
        now = date(2026, 12, 2)
        used(2_000)
        XCTAssertTrue(session.totalBlocked)
        now = date(2026, 11, 30)
        session.watch()
        XCTAssertTrue(session.totalBlocked)
        XCTAssertFalse(session.totalLifted)
        XCTAssertEqual(told, [.reached, .reached])
    }

    /// Also when nothing was used in the later period: a round that saw it is enough.
    func testAClockSetBackRevivesNoLiftWithNothingUsedSince() throws {
        for off in [false, true] {
            hotspotOff = false
            _ = try iPad()
            XCTAssertTrue(session.setTotalLimit(1_000))
            used(1_000)
            try lift()
            hotspotOff = off
            now = date(2026, 12, 1)
            session.watch()
            XCTAssertFalse(session.totalLifted)
            XCTAssertEqual(session.totalUsage.lastMonth.total, 1_000)
            launch()
            now = date(2026, 11, 30)
            session.watch()
            XCTAssertFalse(session.totalLifted, off ? "hotspot off" : "sharing")
            XCTAssertEqual(total, 0, "still the later period's")
        }
    }

    /// Nor does what's used with the clock set back escape the limit.
    func testWithTheClockSetBackUseStillCountsTowardTheLimit() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        now = date(2026, 12, 2)
        used(600)
        now = date(2026, 11, 30)
        used(900)
        XCTAssertFalse(session.totalBlocked)
        XCTAssertEqual(total, 900)
        used(1_100)
        XCTAssertTrue(session.totalBlocked)
    }

    /// With the clock set back, the count is the later period's, and so is the day it resets, which
    /// a lift lasts until.
    func testWithTheClockSetBackTheDayIsTheCountsOwn() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        now = date(2026, 12, 2)
        used(1_000)
        now = date(2026, 11, 30)
        session.watch()
        XCTAssertTrue(session.totalBlocked)
        XCTAssertEqual(session.totalBlockedUntil, LimitAlert.day(date(2027, 1, 1, 0), calendar: calendar))
        XCTAssertEqual(session.totalPeriod, DateInterval(start: date(2026, 12, 1, 0), end: date(2027, 1, 1, 0)))
        XCTAssertFalse(session.liftTotalLimit(1_000, in: session.period), "not the period it's in")
        try lift()
        now = date(2026, 12, 20)
        session.watch()
        XCTAssertFalse(session.totalBlocked)
        now = date(2027, 1, 1)
        session.watch()
        XCTAssertFalse(session.totalLifted)
    }

    // MARK: Counted

    func testARemovedDevicesUseStaysInTheTotal() throws {
        let ipad = try iPad()
        _ = try add("Phone")
        XCTAssertTrue(session.setTotalLimit(1_000))
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 600)]
        used(600)
        XCTAssertTrue(session.removeWireGuardDevice(ipad.id))
        XCTAssertEqual(total, 600)
        used(1_000)
        XCTAssertEqual(total, 1_000)
        XCTAssertTrue(session.totalBlocked)
    }

    /// The server's totals hold the proxy's bytes already, see `flow` in WireGuard/server.go.
    func testTheProxysBytesCountOnce() throws {
        _ = try iPad()
        XCTAssertTrue(session.setProxy(on: true))
        server.proxyTraffic = TrafficTotals(bytesUp: 0, bytesDown: 400)
        used(400)
        XCTAssertEqual(total, 400)
        XCTAssertEqual(session.usage(of: try XCTUnwrap(session.proxy?.id)).thisMonth.total, 400)
    }

    /// A device given a new config counts in full again under its id, but its bytes are in the
    /// server's totals once.
    func testAReplacedDeviceAtANewAddressCountsOnce() throws {
        let ipad = try iPad()
        used(500)
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        server.peerTraffic = [ready.address: TrafficTotals(bytesUp: 0, bytesDown: 300)]
        used(800)
        XCTAssertEqual(session.wireGuardPeers.map(\.address), [ready.address], "claimed")
        session.sampleTraffic()
        XCTAssertEqual(total, 800)
    }

    /// The first launch with a total starts it from this period: each device's month or days,
    /// whichever has more, before the removed one's month is dropped.
    func testAnUpgradeStartsTheTotalFromThisPeriod() throws {
        fresh()
        var setup = WireGuardSetup.new()
        let ipad = try XCTUnwrap(setup.addPeer(name: "iPad"))
        setup.totalLimit = 170
        secrets.data = try JSONEncoder().encode(setup)
        let removed = UUID()
        var old = MonthlyUsage()
        old.record([ipad.id: TrafficTotals(bytesUp: 0, bytesDown: 100), removed: TrafficTotals(bytesUp: 0, bytesDown: 50)], at: now, calendar: calendar)
        old.save(to: usageDefaults)
        history.add(TrafficTotals(bytesUp: 0, bytesDown: 40), to: ipad.id, name: "iPad", at: now, in: calendar.timeZone)
        history.add(TrafficTotals(bytesUp: 0, bytesDown: 70), to: removed, name: "Old", at: now, in: calendar.timeZone)
        secrets.failing = true
        launch()
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).total(at: now, calendar: calendar).thisMonth.total, 0, "not before the devices are known")
        secrets.failing = false
        session.syncWithHotspot()
        XCTAssertEqual(total, 170)
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).total(at: now, calendar: calendar).thisMonth.total, 170, "saved at once")
        everyoneIsKeptOut(server.setups.first)
        launch()
        XCTAssertEqual(total, 170, "once")
        everyoneIsKeptOut(server.setups.first)
    }

    /// A device removed while the history can't be read keeps its month in the total.
    func testADeviceRemovedBeforeTheHistoryIsReadStaysCounted() throws {
        fresh()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TotalLimitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("usage-history.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var setup = WireGuardSetup.new()
        let ipad = try XCTUnwrap(setup.addPeer(name: "iPad"))
        secrets.data = try JSONEncoder().encode(setup)
        var old = MonthlyUsage()
        old.record([ipad.id: TrafficTotals(bytesUp: 0, bytesDown: 1_000)], at: now, calendar: calendar)
        old.save(to: usageDefaults)
        history = UsageHistoryStore(url: url)
        launch()
        history.add(TrafficTotals(bytesUp: 0, bytesDown: 100), to: ipad.id, name: "iPad", at: now, in: calendar.timeZone)
        XCTAssertTrue(session.removeWireGuardDevice(ipad.id))
        XCTAssertEqual(session.usage(of: ipad.id), MonthlyUsage.Usage(), "gone as a device")
        XCTAssertEqual(total, 1_000)
        session.saveUsage()
        launch()
        XCTAssertEqual(total, 1_000, "saved")
        try FileManager.default.removeItem(at: url)
        session.watch()
        XCTAssertEqual(total, 1_000)
    }

    /// Nor does what a new config used before it could be saved count twice: once under the code's
    /// id, and in full under the device's.
    func testANewConfigSavedLateBeforeTheHistoryIsReadCountsOnce() throws {
        fresh()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TotalLimitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("usage-history.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var setup = WireGuardSetup.new()
        let ipad = try XCTUnwrap(setup.addPeer(name: "iPad"))
        secrets.data = try JSONEncoder().encode(setup)
        history = UsageHistoryStore(url: url)
        launch()
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        secrets.savesFail = true
        server.connected = [ready.address]
        server.peerTraffic = [ready.address: TrafficTotals(bytesUp: 0, bytesDown: 300)]
        used(300)
        XCTAssertEqual(total, 300)
        secrets.savesFail = false
        used(300)
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.address), [ready.address], "claimed")
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth.total, 300)
        XCTAssertEqual(total, 300)
        session.saveUsage()
        launch()
        XCTAssertEqual(total, 300)
        try FileManager.default.removeItem(at: url)
        session.watch()
        XCTAssertEqual(total, 300)
    }

    /// The clock rules hold before the history can be read too: a round in the next period is enough
    /// to end a lift, and what's used after the clock went back counts.
    func testAClockSetBackBeforeTheHistoryIsReadRevivesNoLift() throws {
        fresh()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TotalLimitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("usage-history.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var setup = WireGuardSetup.new()
        let ipad = try XCTUnwrap(setup.addPeer(name: "iPad"))
        setup.totalLimit = 1_000
        secrets.data = try JSONEncoder().encode(setup)
        var old = MonthlyUsage()
        old.record([ipad.id: TrafficTotals(bytesUp: 0, bytesDown: 1_000)], at: now, calendar: calendar)
        old.save(to: usageDefaults)
        history = UsageHistoryStore(url: url)
        launch()
        XCTAssertTrue(session.totalBlocked)
        try lift()
        now = date(2026, 12, 1)
        session.watch()
        XCTAssertFalse(session.totalLifted)
        launch()
        now = date(2026, 11, 30)
        session.watch()
        XCTAssertFalse(session.totalLifted)
        XCTAssertEqual(total, 0)
        used(600)
        XCTAssertEqual(total, 600)
        try FileManager.default.removeItem(at: url)
        history.add(TrafficTotals(bytesUp: 0, bytesDown: 5_000), to: ipad.id, name: "iPad", at: date(2026, 11, 9), in: calendar.timeZone)
        session.watch()
        XCTAssertEqual(total, 600, "the history's days are the earlier period's")
    }

    /// The same with the setup readable at launch.
    func testAnUpgradeStartsTheTotalAtLaunch() throws {
        _ = try iPad()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(usageDefaults.data(forKey: MonthlyUsage.key))) as? [String: Any])
        json.removeValue(forKey: "total")
        json.removeValue(forKey: "devices")
        json["devices"] = [String]()
        usageDefaults.set(try JSONSerialization.data(withJSONObject: json), forKey: MonthlyUsage.key)
        history.add(TrafficTotals(bytesUp: 0, bytesDown: 70), to: UUID(), name: "Old", at: now, in: calendar.timeZone)
        hotspotOff = true // nothing counted, so nothing else saves
        launch()
        XCTAssertEqual(total, 70)
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).total(at: now, calendar: calendar).thisMonth.total, 70)
    }

    /// While the history can't be read the total runs on the devices' months, and it's asked again: a removed
    /// device's days aren't lost, and what's used meanwhile counts once.
    func testAnUpgradeWaitsForAHistoryThatCantBeReadYet() throws {
        fresh()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TotalLimitTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("usage-history.json"), kept = folder.appendingPathComponent("kept.json")
        let before = UsageHistoryStore(url: url)
        before.add(TrafficTotals(bytesUp: 0, bytesDown: 70), to: UUID(), name: "Old", at: now, in: calendar.timeZone)
        before.save(at: now, in: calendar.timeZone)
        try FileManager.default.moveItem(at: url, to: kept)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) // reads as an error, not as missing
        var setup = WireGuardSetup.new()
        let ipad = try XCTUnwrap(setup.addPeer(name: "iPad"))
        setup.totalLimit = 200
        secrets.data = try JSONEncoder().encode(setup)
        var old = MonthlyUsage()
        old.record([ipad.id: TrafficTotals(bytesUp: 0, bytesDown: 100)], at: now, calendar: calendar)
        old.save(to: usageDefaults)
        history = UsageHistoryStore(url: url)
        launch()
        XCTAssertEqual(total, 100)
        func iPadUsed(_ bytes: UInt64) {
            server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: bytes)]
            used(bytes)
        }
        iPadUsed(20)
        XCTAssertEqual(total, 120)
        XCTAssertFalse(session.totalBlocked)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: kept, to: url)
        session.watch()
        XCTAssertEqual(total, 190)
        iPadUsed(30)
        XCTAssertEqual(total, 200)
        XCTAssertTrue(session.totalBlocked)
    }

    // MARK: Nobody counts as connected

    func testWhileBlockedNobodyCountsAsConnected() throws {
        let ipad = try iPad()
        var events: [(event: StatsEvent, devices: Set<UUID>)] = []
        session.onStats = { events.append(($0, $1.devices)) }
        XCTAssertEqual(session.wireGuardConnected, [ipad.address])
        XCTAssertTrue(session.setTotalLimit(1_000))
        XCTAssertFalse(session.keptOut)
        used(1_000)
        XCTAssertEqual(session.wireGuardConnected, [])
        XCTAssertEqual(session.connectedPeers, [])
        XCTAssertTrue(session.keptOut, "so nothing is told as gone, nor as back, see Notifier")
        XCTAssertEqual(session.notifiedPeers.map(\.id), [ipad.id])
        XCTAssertEqual(events.first { $0.event == .devicesChanged }?.devices, [], "no drop to come")
        session.watch()
        XCTAssertEqual(events.last { $0.event == .round }?.devices, [])
        try lift()
        XCTAssertEqual(session.wireGuardConnected, [ipad.address], "at once")
        XCTAssertFalse(session.keptOut)
    }

    func testWhileBlockedAHandshakeIsNoConnection() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        server.handshakes = [ipad.address: now.addingTimeInterval(60)]
        now += 120
        session.sampleTraffic()
        XCTAssertNil(session.lastConnected(of: ipad.id))
    }

    /// Nobody gets through, so a tunnel that's up, a pause that ends soon or the proxy's last bytes
    /// don't keep sharing on.
    func testTheIdleStopRunsWhileBlocked() throws {
        let ipad = try iPad()
        let phone = try add("Phone")
        server.connected = [ipad.address, phone.address]
        XCTAssertTrue(session.setProxy(on: true))
        session.pauseWireGuardDevice(phone.id, for: .hour)
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        idleAfter = .tenMinutes
        session.leftScreen()
        session.enteredBackground()
        session.watch()
        server.proxyTraffic = TrafficTotals(bytesUp: 0, bytesDown: 1)
        now += 601
        session.watch()
        XCTAssertNotNil(session.idleStopped)
    }

    // MARK: Saved

    func testTheTotalLimitIsSavedWithTheSetupAndAnOlderSetupHasNone() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        let none = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(setup)) as? [String: Any])
        XCTAssertNil(none["totalLimit"], "no limit saves nothing, like a setup from before")
        XCTAssertNil(try JSONDecoder().decode(WireGuardSetup.self, from: JSONEncoder().encode(setup)).totalLimit)
        setup.totalLimit = 10_000_000_000
        XCTAssertEqual(try JSONDecoder().decode(WireGuardSetup.self, from: JSONEncoder().encode(setup)), setup)
    }

    func testATotalLimitThatCantBeSavedChangesNothing() {
        let secrets = FlakySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertTrue(devices.limitTotal(1_000))
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.totalLimit, 1_000)
        secrets.savesFail = true
        XCTAssertFalse(devices.limitTotal(2_000))
        XCTAssertEqual(devices.setup.totalLimit, 1_000)
    }

    // MARK: Told

    func testTheTotalsNoticesSayHowMuchAndUntilWhen() {
        let us = Locale(identifier: "en_US")
        let november = DateInterval(start: date(2026, 11, 1, 0), end: date(2026, 12, 1, 0))
        let near = LimitAlert(device: nil, name: "", kind: .near, used: 9_100_000_000, limit: 10_000_000_000, period: november)
        let reached = LimitAlert(device: nil, name: "", kind: .reached, used: 10_000_000_000, limit: 10_000_000_000, period: november)
        XCTAssertEqual(near.notice(calendar: calendar, locale: us),
                       Notice(kind: .limit, id: "limit-total", title: "Total data is near its limit",
                              body: "Tether used 9.1 GB of its 10 GB total limit this month."))
        XCTAssertEqual(reached.notice(calendar: calendar, locale: us),
                       Notice(kind: .limit, id: "limit-total", title: "Total data limit reached",
                              body: "Tether used 10 GB this month. Nothing goes through it until December 1, or until you lift the limit."))
        let from15th = DateInterval(start: date(2026, 11, 15, 0), end: date(2026, 12, 15, 0))
        XCTAssertEqual(LimitAlert(device: nil, name: "", kind: .near, used: 9_100_000_000, limit: 10_000_000_000, period: from15th)
            .notice(calendar: calendar, locale: us).body, "Tether used 9.1 GB of its 10 GB total limit since Nov 15.")
        XCTAssertEqual(LimitAlert(device: nil, name: "", kind: .reached, used: 1, limit: 10_000_000_000, period: from15th)
            .notice(calendar: calendar, locale: us).body,
                       "Tether used 10 GB since Nov 15. Nothing goes through it until December 15, or until you lift the limit.")
        XCTAssertNotEqual(near.id, reached.id)
        let longer = DateInterval(start: date(2026, 11, 1, 0), end: date(2026, 12, 15, 0))
        XCTAssertEqual(LimitAlert(device: nil, name: "", kind: .near, used: 1, limit: 10_000_000_000, period: longer).id, near.id,
                       "a new reset day tells nothing again")
    }

    /// The block is told once, and nobody is told as gone for it, nor back when the count resets.
    func testNobodyIsToldAsGoneOrBackForTheBlock() throws {
        _ = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        let defaults = UserDefaults(suiteName: "TotalLimitTests.notifier")!
        defaults.removePersistentDomain(forName: "TotalLimitTests.notifier")
        var notifier = Notifier(defaults: defaults, calendar: calendar)
        session.leftScreen()
        func round() -> [String] {
            session.watch()
            return notifier.check(Notifier.Round(now: now, onScreen: false, hotspot: session.running, sharing: session.sharing,
                                                 devices: session.notifiedPeers, connected: session.connectedNow,
                                                 limitAlerts: session.limitAlerts, keptOut: session.keptOut)).map(\.title)
        }
        XCTAssertEqual(round(), [])
        server.totals = TrafficTotals(bytesUp: 0, bytesDown: 1_000)
        XCTAssertEqual(round(), ["Total data limit reached"])
        now += 3_600
        XCTAssertEqual(round(), [])
        now = date(2026, 12, 1)
        XCTAssertEqual(round(), [])
        XCTAssertFalse(session.totalBlocked)
    }

    /// However many devices reach their own limit after it, before it's told.
    func testTheTotalsAlertStaysWhenManyDevicesCrossAfterIt() throws {
        _ = try iPad()
        let peers = try (1...21).map { try add("Device \($0)") }
        for peer in peers { XCTAssertTrue(session.setLimit(peer.id, 100)) }
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        server.peerTraffic = Dictionary(uniqueKeysWithValues: peers.map { ($0.address, TrafficTotals(bytesUp: 0, bytesDown: 200)) })
        session.sampleTraffic()
        XCTAssertEqual(told, [.reached])
        XCTAssertEqual(session.limitAlerts.filter { $0.device != nil }.count, 20)
    }

    // MARK: The screens' and the actions' words

    func testShortcutsSayWhatTheTotalBlocks() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        let until = "December 1"
        XCTAssertEqual(session.shortcutState().totalBlockedUntil, until)
        XCTAssertEqual(session.shortcutDevices()?.map(\.status), ["Kept out, total limit"])
        XCTAssertEqual(session.shortcutResume(ipad.id, named: "iPad"), ShortcutReply.notPaused("iPad", totalBlockedUntil: until))
        XCTAssertTrue(session.totalBlocked, "no action lifts it")
        session.pauseWireGuardDevice(ipad.id)
        XCTAssertEqual(session.shortcutResume(ipad.id, named: "iPad"), ShortcutReply.resumed("iPad", totalBlockedUntil: until))
        XCTAssertNil(savedPause(ipad))
        XCTAssertTrue(session.totalBlocked)
        try lift()
        XCTAssertNil(session.shortcutState().totalBlockedUntil)
    }

    /// The count started over since the last round: the action says so, not what that round saw.
    func testShortcutsRightAfterTheResetSayNothingIsBlocked() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setTotalLimit(1_000))
        for (n, ask) in ["state", "devices", "resume"].enumerated() {
            used(1_000 * UInt64(n + 1))
            XCTAssertTrue(session.totalBlocked, ask)
            now = calendar.date(byAdding: .month, value: 1, to: now)!
            session.syncWithHotspot()
            switch ask {
            case "state": XCTAssertNil(session.shortcutState().totalBlockedUntil)
            case "devices": XCTAssertEqual(session.shortcutDevices()?.map(\.status), ["Connected"])
            default: XCTAssertEqual(session.shortcutResume(ipad.id, named: "iPad"), ShortcutReply.notPaused("iPad", totalBlockedUntil: nil))
            }
            XCTAssertFalse(session.totalBlocked, ask)
        }
    }

    /// The status card doesn't say Sharing then, so nothing measures the carrier for its card.
    func testTheCarrierIsntMeasuredAtTheTotal() throws {
        _ = try iPad()
        session.homeInFront = true
        XCTAssertTrue(session.setTotalLimit(1_000))
        used(1_000)
        let probes = server.carrierCalls.count
        session.measureCarrier()
        XCTAssertEqual(server.carrierCalls.count, probes)
        try lift()
        session.measureCarrier()
        XCTAssertGreaterThan(server.carrierCalls.count, probes)
    }
}

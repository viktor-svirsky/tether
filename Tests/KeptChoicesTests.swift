import XCTest
@testable import TetherCore

/// The three choices kept in the Keychain for an install that drops the settings: local networks, Only
/// share through a VPN and anonymous stats. A launch here does what `Model` does, in its order.
@MainActor
final class KeptChoicesTests: XCTestCase {
    private static let suite = "KeptChoicesTests"
    private let hotspot = "172.20.10.1"
    private let now = StatsTests.now
    private var directory: URL!
    private var defaults: UserDefaults!
    /// The Keychain's two items: the setup, and the copy.
    private var setupSecrets: FlakySecrets!
    private var store: FlakySecrets!
    private var log: [String] = []

    private var choices: KeptChoices!
    private var stats: StatsCenter!
    private var transport: FakeStatsTransport!
    private var server: FakeServer!
    private var session: HotspotSession!
    private var vpn: String?

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("KeptChoicesTests-\(UUID().uuidString)")
        defaults = UserDefaults(suiteName: Self.suite)
        defaults.removePersistentDomain(forName: Self.suite)
        setupSecrets = FlakySecrets()
        store = FlakySecrets()
        log = []
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: Self.suite)
    }

    private var queue: StatsQueue { StatsQueue(url: directory.appendingPathComponent("stats-queue.json")) }

    /// Off screen, on the hotspot, with no VPN. The first round is `round()`.
    private func launch(introduced: Bool = false) {
        let defaults = defaults!, setupSecrets = setupSecrets!
        let choices = KeptChoices(defaults: defaults, store: store) { [unowned self] in log.append($0) }
        self.choices = choices
        transport = FakeStatsTransport(statuses: [200])
        stats = StatsCenter(defaults: defaults, queue: queue,
                            config: StatsConfig(url: "https://example.supabase.co/functions/v1/ingest", key: "sb_publishable_test")!,
                            appVersion: "1.16", choiceKnown: choices.statsKnown, transport: transport, now: now)
        let settle = { choices.settleLocalNetworks(introduced: introduced, savedSetup: { try setupSecrets.load() }) }
        settle()
        server = FakeServer()
        session = HotspotSession(devices: WireGuardDevices(secrets: setupSecrets), server: server, keepAlive: FakeSound(), page: FakePage(),
                                 sceneActive: false, hotspotAddress: { [hotspot] in hotspot },
                                 blockLocal: {
                                     settle()
                                     return !LocalNetworks.allowed(in: defaults)
                                 },
                                 settingsDefaults: defaults, now: { [now] in now },
                                 internetVPN: { [unowned self] in Interfaces.Reading(vpn: vpn) }, onlyThroughVPN: { choices.onlyThroughVPN })
        choices.keep()
    }

    private func round() {
        session.watch()
        if choices.statsKnown { stats.choiceIsKnown(now: now) }
        choices.keep()
    }

    /// The settings are gone, and the Keychain stays.
    private func loseSettings() { defaults.removePersistentDomain(forName: Self.suite) }

    private func lock(_ locked: Bool) {
        setupSecrets.failing = locked
        store.failing = locked
    }

    private func saveSetupWithADevice() throws {
        var setup = WireGuardSetup.new()
        _ = try XCTUnwrap(setup.addPeer(name: "iPad"))
        setupSecrets.data = try JSONEncoder().encode(setup)
    }

    private func set(local: Bool? = nil, vpn: Bool? = nil, stats: Bool? = nil) {
        if let local { defaults.set(local, forKey: LocalNetworks.key) }
        if let vpn { defaults.set(vpn, forKey: HotspotSession.onlyThroughVPNKey) }
        if let stats { defaults.set(stats, forKey: Stats.onKey) }
    }

    /// What the settings have, a missing one as nil.
    private var settings: KeptChoices.Choices {
        KeptChoices.Choices(localNetworks: defaults.object(forKey: LocalNetworks.key) as? Bool,
                            onlyThroughVPN: defaults.object(forKey: HotspotSession.onlyThroughVPNKey) as? Bool,
                            stats: defaults.object(forKey: Stats.onKey) as? Bool)
    }

    private func kept() throws -> KeptChoices.Choices {
        try JSONDecoder().decode(KeptChoices.Choices.self, from: XCTUnwrap(store.data))
    }

    private typealias Choices = KeptChoices.Choices

    // MARK: What's kept

    /// A first launch has the defaults, and keeps apart what was never chosen from what's off.
    func testAFirstLaunchKeepsOnlyWhatWasDecided() throws {
        launch()
        XCTAssertFalse(LocalNetworks.allowed(in: defaults))
        XCTAssertFalse(choices.onlyThroughVPN)
        XCTAssertTrue(stats.isOn)
        XCTAssertEqual(settings, Choices(localNetworks: false))
        XCTAssertEqual(try kept(), Choices(localNetworks: false))
    }

    /// The first launch of this version over an older one copies what's there and changes none of it.
    func testAnUpdateCopiesTheSettingsItHas() throws {
        try saveSetupWithADevice()
        set(local: false, vpn: true, stats: false)
        launch(introduced: true)
        let all = Choices(localNetworks: false, onlyThroughVPN: true, stats: false)
        XCTAssertEqual(settings, all)
        XCTAssertEqual(try kept(), all)
    }

    /// From before the local networks setting, with nothing kept: decided as before.
    func testAnUpdateFromBeforeTheSettingStillReachesTheLocalNetworks() throws {
        try saveSetupWithADevice()
        launch()
        XCTAssertTrue(LocalNetworks.allowed(in: defaults))
        XCTAssertEqual(try kept(), Choices(localNetworks: true))
    }

    func testAnUnchangedRoundWritesNothing() {
        set(vpn: true)
        launch()
        let tries = store.tries
        XCTAssertGreaterThan(tries, 0)
        round()
        XCTAssertEqual(store.tries, tries)
    }

    func testACopyThatCouldntBeSavedIsTriedAgainAndLoggedOnce() throws {
        store.savesFail = true
        set(vpn: true)
        launch()
        round()
        round()
        XCTAssertNil(store.data)
        XCTAssertEqual(log.filter { $0.contains("couldn't be copied") }.count, 1, "\(log)")
        store.savesFail = false
        round()
        XCTAssertEqual(try kept().onlyThroughVPN, true)
    }

    // MARK: A reinstall

    /// Every value comes back as it was chosen, off as off and on as on, and again after a change.
    func testEachChoiceComesBackAfterEveryReinstall() throws {
        try saveSetupWithADevice()
        launch()
        for all in [Choices(localNetworks: false, onlyThroughVPN: true, stats: false),
                    Choices(localNetworks: true, onlyThroughVPN: false, stats: true),
                    Choices(localNetworks: false, onlyThroughVPN: true, stats: false)] {
            set(local: all.localNetworks, vpn: all.onlyThroughVPN, stats: all.stats)
            choices.keep()
            loseSettings()
            launch()
            XCTAssertEqual(settings, all)
        }
    }

    func testOnlyWhatsMissingIsPutBack() throws {
        store.data = try JSONEncoder().encode(Choices(localNetworks: false, onlyThroughVPN: true, stats: false))
        set(local: true, vpn: false)
        launch()
        let expected = Choices(localNetworks: true, onlyThroughVPN: false, stats: false)
        XCTAssertEqual(settings, expected, "a setting that's there wins over the copy")
        XCTAssertEqual(try kept(), expected, "and the copy follows it")
    }

    /// Only share through a VPN comes back before the first start, so no device gets through for a
    /// moment, and neither do the local networks open.
    func testTheFirstStartAfterAReinstallKeepsTheDevicesOut() throws {
        try saveSetupWithADevice()
        set(local: false, vpn: true)
        launch()
        loseSettings()
        launch()
        round()
        XCTAssertEqual(server.starts.count, 1)
        XCTAssertEqual(server.setups.first?.peers.map(\.paused), [.byYou])
        XCTAssertEqual(server.lastBlockLocal, true)
        XCTAssertTrue(session.blockedWithoutVPN)
    }

    func testStatsTurnedOffStayOffAfterAReinstall() async {
        launch()
        stats.setOn(false)
        choices.keep()
        loseSettings()
        launch()
        XCTAssertFalse(stats.isOn)
        XCTAssertNil(stats.onSince)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        XCTAssertEqual(stats.rows, [])
        XCTAssertEqual(queue.load(), [])
        let result = await stats.send(now: now)
        XCTAssertEqual(result, .notDue)
        XCTAssertEqual(transport.bodies.count, 0)
    }

    func testACopyThatDoesntDecodeIsReplaced() throws {
        store.data = Data("not choices".utf8)
        set(vpn: true)
        launch()
        XCTAssertEqual(try kept(), Choices(localNetworks: false, onlyThroughVPN: true))
        XCTAssertEqual(log.count, 1, "\(log)")
    }

    // MARK: A locked Keychain

    /// Settings gone and the Keychain locked, as after a restart: nothing is decided or written, and
    /// each missing choice counts as closed. Once it unlocks, the copy is put back before the start.
    func testALockedKeychainDecidesNothingUntilItUnlocks() throws {
        try saveSetupWithADevice()
        let all = Choices(localNetworks: true, onlyThroughVPN: true, stats: false)
        store.data = try JSONEncoder().encode(all)
        lock(true)
        launch(introduced: true)
        round()
        XCTAssertEqual(settings, Choices())
        XCTAssertFalse(LocalNetworks.allowed(in: defaults))
        XCTAssertTrue(choices.onlyThroughVPN)
        XCTAssertFalse(stats.isOn)
        XCTAssertEqual(server.starts, [])
        XCTAssertEqual(store.tries, 0, "the copy isn't written over")
        XCTAssertEqual(log.count, 1, "\(log)")

        lock(false)
        round()
        XCTAssertEqual(settings, all)
        XCTAssertEqual(server.setups.first?.peers.map(\.paused), [.byYou])
        XCTAssertEqual(server.lastBlockLocal, false)
        XCTAssertFalse(stats.isOn)
    }

    /// The same with nothing ever chosen: the start off screen lets the devices in, though the rounds
    /// before it couldn't tell and kept them out.
    func testUnlockingWithNothingChosenLetsTheDevicesInFromTheStart() throws {
        try saveSetupWithADevice()
        lock(true)
        launch()
        round()
        lock(false)
        round()
        XCTAssertFalse(session.blockedWithoutVPN)
        XCTAssertEqual(server.starts.count, 1)
        XCTAssertEqual(server.setups.first?.peers.map(\.paused), [nil])
        XCTAssertTrue(stats.isOn)
    }

    /// Only the copy can't be read: the devices are kept out until it can.
    func testNoDeviceGetsThroughWhileOnlyTheCopyCantBeRead() throws {
        try saveSetupWithADevice()
        store.failing = true
        launch(introduced: true)
        round()
        XCTAssertEqual(server.setups.first?.peers.map(\.paused), [.byYou])
        XCTAssertEqual(server.lastBlockLocal, true)
        store.failing = false
        round()
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [nil])
        XCTAssertEqual(server.lastBlockLocal, false, "introduced, with nothing kept")
    }

    /// With a VPN on, the devices were never kept out, so nothing else tells the server that the local
    /// networks are open again.
    func testTheLocalNetworksOpenAgainWithAVPNOnOnceTheCopyCanBeRead() throws {
        try saveSetupWithADevice()
        store.data = try JSONEncoder().encode(Choices(localNetworks: true, onlyThroughVPN: true, stats: true))
        store.failing = true
        vpn = "utun4"
        launch(introduced: true)
        round()
        XCTAssertEqual(server.lastBlockLocal, true)
        store.failing = false
        round()
        XCTAssertEqual(server.lastBlockLocal, false)
        let applied = server.setups.count
        round()
        XCTAssertEqual(server.setups.count, applied, "told once")
    }

    /// Settings that are there count, locked or not, and one changed meanwhile stays.
    func testSettingsThatAreThereDontWaitForTheKeychain() throws {
        store.data = try JSONEncoder().encode(Choices(localNetworks: false, onlyThroughVPN: true, stats: false))
        lock(true)
        set(local: true, vpn: false, stats: true)
        launch()
        XCTAssertFalse(choices.onlyThroughVPN)
        XCTAssertTrue(LocalNetworks.allowed(in: defaults))
        XCTAssertTrue(stats.isOn)
        lock(false)
        round()
        XCTAssertEqual(try kept(), Choices(localNetworks: true, onlyThroughVPN: false, stats: true))
    }

    // MARK: A restored backup

    /// A restore cut off before its settings were saved finishes over an older copy, at launch and
    /// once the Keychain unlocks, and the copy follows.
    func testACutOffRestoreWinsOverTheCopy() throws {
        for locked in [false, true] {
            loseSettings()
            var setup = WireGuardSetup.new()
            _ = try XCTUnwrap(setup.addPeer(name: "iPad"))
            setup.pendingRestore = WireGuardSetup.PendingRestore(restoredAt: now, settings: TetherBackup.Settings(onlyThroughVPN: true, localNetworks: false),
                                                                 clearMarks: [])
            setupSecrets.data = try JSONEncoder().encode(setup)
            store.data = try JSONEncoder().encode(Choices(localNetworks: true, onlyThroughVPN: false, stats: false))
            lock(locked)
            launch()
            lock(false)
            round()
            let expected = Choices(localNetworks: false, onlyThroughVPN: true, stats: false)
            XCTAssertEqual(settings, expected, "locked: \(locked)")
            XCTAssertEqual(try kept(), expected, "locked: \(locked)")
            XCTAssertEqual(server.setups.first?.peers.map(\.paused), [.byYou])
            XCTAssertEqual(server.lastBlockLocal, true)
        }
    }

    /// A restore changes the settings, the next round copies them, and a reinstall gives them back.
    func testAReinstallAfterARestoreGivesTheRestoredSettings() throws {
        try saveSetupWithADevice()
        launch()
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup),
                                               settings: TetherBackup.Settings(onlyThroughVPN: true, localNetworks: false)))
        round()
        var saved = try JSONDecoder().decode(WireGuardSetup.self, from: XCTUnwrap(setupSecrets.data))
        saved.pendingRestore = nil // as a minute later
        setupSecrets.data = try JSONEncoder().encode(saved)
        loseSettings()
        launch()
        XCTAssertEqual(settings, Choices(localNetworks: false, onlyThroughVPN: true))
    }

    // MARK: Demos

    func testADemoKeepsItsCopyOutOfTheKeychain() {
        XCTAssertTrue(DemoState(.sharing).choiceSecrets() is InMemorySecrets)
    }
}

import XCTest
@testable import TetherCore

/// Restoring a backup (#372) into the saved setup and the running session, with the fakes: the server
/// stops once and starts once with the backup's key, the old run's counts don't leak into the
/// restored devices, and a restore that can't be saved changes nothing. A restore cut off after the
/// Keychain write is finished at the next launch (#388). The file itself is in BackupTests.
@MainActor
final class BackupRestoreTests: XCTestCase {
    private let hotspot = "172.20.10.1"
    private var server: FakeServer!
    private var secrets: FlakySecrets!
    private var devices: WireGuardDevices!
    private var session: HotspotSession!
    private var address: String?
    private var vpn: String?
    private var sceneActive = true
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    /// Gregorian in UTC, so the reset days fall on the dates the tests name wherever they run. One
    /// test moves it to another time zone.
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private var log: [String] = []
    private let usageDefaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "BackupRestoreTests.usage")!
        defaults.removePersistentDomain(forName: "BackupRestoreTests.usage")
        return defaults
    }()

    /// Where Settings saves, read by the session as the app's is.
    private let settingsDefaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "BackupRestoreTests.settings")!
        defaults.removePersistentDomain(forName: "BackupRestoreTests.settings")
        return defaults
    }()

    override func setUp() async throws {
        try await super.setUp()
        usageDefaults.removePersistentDomain(forName: "BackupRestoreTests.usage")
        settingsDefaults.removePersistentDomain(forName: "BackupRestoreTests.settings")
    }

    /// `saved` is what the Keychain holds at launch, `raw` bytes in its place.
    private func makeSession(saved: WireGuardSetup? = nil, raw: Data? = nil, locked: Bool = false) {
        secrets = FlakySecrets()
        secrets.failing = locked
        secrets.data = raw ?? saved.flatMap { try? JSONEncoder().encode($0) }
        launch()
    }

    /// A launch over what the Keychain and the defaults hold now, as after a crash.
    private func launch() {
        server = FakeServer()
        devices = WireGuardDevices(secrets: secrets)
        let settings = settingsDefaults
        session = HotspotSession(devices: devices, server: server, keepAlive: FakeSound(), page: FakePage(), sceneActive: sceneActive,
                                 hotspotAddress: { [unowned self] in address },
                                 dns: { DNSChoice.upstream(in: settings) }, blockLocal: { !LocalNetworks.allowed(in: settings) },
                                 usageDefaults: usageDefaults, settingsDefaults: settings, calendar: calendar,
                                 now: { [unowned self] in now }, resetDay: { ResetDay.saved(in: settings) },
                                 internetVPN: { [unowned self] in Interfaces.Reading(vpn: vpn) },
                                 onlyThroughVPN: { settings.bool(forKey: HotspotSession.onlyThroughVPNKey) },
                                 log: { [unowned self] in log.append($0) })
    }

    /// This iPhone: the iPad at 10.7.0.2 and the Pixel at 10.7.0.3, sharing.
    private func sharing() throws -> (ipad: WireGuardSetup.Peer, pixel: WireGuardSetup.Peer) {
        var here = WireGuardSetup.new()
        let ipad = try XCTUnwrap(here.addPeer(name: "iPad"))
        let pixel = try XCTUnwrap(here.addPeer(name: "Pixel"))
        makeSession(saved: here)
        address = hotspot
        session.syncWithHotspot()
        XCTAssertTrue(server.running)
        return (ipad, pixel)
    }

    /// A backup made elsewhere: its own server key, a MacBook at 10.7.0.2.
    private func otherBackup(limit: UInt64? = nil, pause: WireGuardSetup.Pause? = nil) throws -> (setup: WireGuardSetup, mac: WireGuardSetup.Peer) {
        var other = WireGuardSetup.new()
        var mac = try XCTUnwrap(other.addPeer(name: "MacBook"))
        if let limit { other.limitPeer(mac.id, limit) }
        if let pause { other.pausePeer(mac.id, pause) }
        mac = other.peers[0]
        return (other, mac)
    }

    private func gigabytes(_ n: UInt64) -> TrafficTotals { TrafficTotals(bytesUp: 0, bytesDown: n * 1_000_000_000) }

    /// A backup's settings with Only share through a VPN on, the local networks kept out, and Quad9.
    private func vpnOnly() -> TetherBackup.Settings {
        TetherBackup.Settings(onlyThroughVPN: true, dns: DNSChoice.quad9.rawValue, localNetworks: false)
    }

    /// What the Keychain holds now.
    private func stored() throws -> WireGuardSetup {
        try JSONDecoder().decode(WireGuardSetup.self, from: try XCTUnwrap(secrets.data))
    }

    // MARK: WireGuardDevices

    /// The backup's devices with a new ready device at a free address, saved before it's used.
    func testARestoreIsSavedWithANewReadyDevice() throws {
        let saved = InMemorySecrets()
        let devices = WireGuardDevices(secrets: saved)
        let oldReady = try XCTUnwrap(devices.setup.ready)
        var backup = try otherBackup().setup
        backup.prepareReady()
        try devices.restore(backup)
        XCTAssertEqual(devices.setup.serverPrivateKey, backup.serverPrivateKey)
        XCTAssertEqual(devices.setup.peers, backup.peers)
        let ready = try XCTUnwrap(devices.setup.ready)
        XCTAssertNotEqual(ready.privateKey, oldReady.privateKey)
        XCTAssertNotEqual(ready.privateKey, backup.ready?.privateKey, "never a ready device from the file")
        XCTAssertFalse(backup.peers.map(\.address).contains(ready.address))
        let stored = try JSONDecoder().decode(WireGuardSetup.self, from: try XCTUnwrap(saved.data))
        XCTAssertEqual(stored, devices.setup)
    }

    /// A record this version can't decode, here one without `clearMarks`, is dropped, not the setup
    /// with it: the devices stay, and nothing asks to start over.
    func testARecordThatCantBeReadIsDroppedNotTheSetup() throws {
        var here = WireGuardSetup.new()
        _ = try XCTUnwrap(here.addPeer(name: "iPad"))
        here.pendingRestore = WireGuardSetup.PendingRestore(restoredAt: now, settings: vpnOnly(), clearMarks: [UUID()])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(here)) as? [String: Any])
        var record = try XCTUnwrap(json["pendingRestore"] as? [String: Any])
        record["clearMarks"] = nil
        json["pendingRestore"] = record
        let saved = InMemorySecrets()
        saved.data = try JSONSerialization.data(withJSONObject: json)
        let devices = WireGuardDevices(secrets: saved)
        XCTAssertTrue(devices.loaded)
        XCTAssertFalse(devices.needsReset)
        XCTAssertEqual(devices.setup.peers, here.peers)
        XCTAssertNil(devices.setup.pendingRestore)
    }

    /// A record saved before `clearUsage` was added (#396) is still read, with nothing to clear, so a
    /// restore cut off by that version still finishes.
    func testARecordFromBeforeClearUsageIsStillRead() throws {
        var here = WireGuardSetup.new()
        _ = try XCTUnwrap(here.addPeer(name: "iPad"))
        let mark = UUID()
        here.pendingRestore = WireGuardSetup.PendingRestore(restoredAt: now, settings: vpnOnly(), clearMarks: [mark], clearUsage: [UUID()])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(here)) as? [String: Any])
        var record = try XCTUnwrap(json["pendingRestore"] as? [String: Any])
        record["clearUsage"] = nil
        json["pendingRestore"] = record
        let saved = InMemorySecrets()
        saved.data = try JSONSerialization.data(withJSONObject: json)
        let pending = try XCTUnwrap(WireGuardDevices(secrets: saved).setup.pendingRestore)
        XCTAssertEqual(pending.clearMarks, [mark])
        XCTAssertEqual(pending.clearUsage, [])
        XCTAssertEqual(pending.settings, vpnOnly())
    }

    func testARestoreThatCantBeSavedChangesNothing() throws {
        let before = WireGuardSetup.new()
        let devices = WireGuardDevices(secrets: UnsavableSecrets(try JSONEncoder().encode(before)))
        let loaded = devices.setup
        XCTAssertThrowsError(try devices.restore(try otherBackup().setup))
        XCTAssertEqual(devices.setup, loaded)
        XCTAssertTrue(devices.loaded)
    }

    // MARK: The session

    /// Sharing: the server stops once and starts once, with the backup's key, the old run's usage is
    /// counted first, and the devices not in the backup lose their counts.
    func testARestoreWhileSharingRestartsOnceWithTheBackupsKey() throws {
        let (ipad, pixel) = try sharing()
        server.peerTraffic = ["10.7.0.3": gigabytes(2)]
        session.sampleTraffic()
        XCTAssertEqual(session.usage(of: pixel.id).thisMonth, gigabytes(2))
        let starts = server.starts.count
        let (backup, mac) = try otherBackup()
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertEqual(server.stops, 1)
        XCTAssertEqual(server.starts.count, starts + 1)
        XCTAssertTrue(server.running)
        XCTAssertEqual(server.lastSetup?.serverPrivateKey, backup.serverPrivateKey)
        XCTAssertEqual(server.lastSetup?.peers.map(\.id), [mac.id])
        XCTAssertEqual(session.wireGuardPeers.map(\.id), [mac.id])
        XCTAssertEqual(session.usage(of: pixel.id).thisMonth, TrafficTotals(), "not in the backup")
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, TrafficTotals())
        XCTAssertTrue(log.contains("WireGuard setup restored from a backup, 1 devices"), "\(log)")
    }

    /// The MacBook comes back at 10.7.0.2, where the iPad used 5 GB under another id: it gets none
    /// of those bytes, and its 1 GB limit doesn't pause it.
    func testARestoredDeviceGetsNoneOfTheBytesItsAddressCarried() throws {
        let (ipad, _) = try sharing()
        server.peerTraffic = ["10.7.0.2": gigabytes(5)]
        session.sampleTraffic()
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, gigabytes(5))
        let (backup, mac) = try otherBackup(limit: 1_000_000_000)
        XCTAssertEqual(mac.address, "10.7.0.2")
        XCTAssertTrue(session.restoreWireGuard(backup))
        session.sampleTraffic()
        session.watch()
        XCTAssertEqual(session.usage(of: mac.id).thisMonth, TrafficTotals())
        XCTAssertNil(session.wireGuardPeers.first?.paused)
        XCTAssertNil(server.lastSetup?.peers.first?.paused)
    }

    /// A device kept in the backup, same id and address, keeps what it used this month, and counts
    /// the new run from zero.
    func testADeviceInTheBackupKeepsItsCount() throws {
        let (ipad, _) = try sharing()
        server.peerTraffic = ["10.7.0.2": gigabytes(3)]
        session.sampleTraffic()
        let backup = try XCTUnwrap(session.backupSetup)
        XCTAssertTrue(session.restoreWireGuard(backup))
        server.peerTraffic = ["10.7.0.2": TrafficTotals(bytesUp: 0, bytesDown: 1_000)]
        session.sampleTraffic()
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, TrafficTotals(bytesUp: 0, bytesDown: 3_000_001_000))
    }

    /// Paused at its limit in the backup, on a phone that counted nothing for it: the first round resumes it.
    func testADevicePausedAtItsLimitResumesAtTheFirstRound() throws {
        _ = try sharing()
        let (backup, mac) = try otherBackup(limit: 1_000_000_000, pause: .atLimit)
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertEqual(server.lastSetup?.peers.first?.paused, .atLimit)
        session.watch()
        XCTAssertNil(session.wireGuardPeers.first { $0.id == mac.id }?.paused)
        XCTAssertNil(server.lastSetup?.peers.first?.paused)
    }

    /// Not sharing: nothing starts until the hotspot's round, and then with the backup's key.
    func testARestoreWhileStoppedStartsNothingUntilTheHotspot() throws {
        makeSession(saved: WireGuardSetup.new())
        let (backup, _) = try otherBackup()
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertEqual(server.starts, [])
        XCTAssertFalse(server.running)
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(server.starts.count, 1)
        XCTAssertEqual(server.lastSetup?.serverPrivateKey, backup.serverPrivateKey)
    }

    /// A save that fails leaves the old setup running, with the old key, never stopped.
    func testASaveThatFailsLeavesTheOldSetupRunning() throws {
        _ = try sharing()
        let oldKey = devices.setup.serverPrivateKey
        let starts = server.starts.count
        settingsDefaults.set(true, forKey: LocalNetworks.key)
        let settingsBefore = settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings")
        secrets.savesFail = true
        XCTAssertFalse(session.restoreWireGuard(try otherBackup().setup, settings: vpnOnly()))
        XCTAssertEqual(settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings") as NSDictionary?,
                       settingsBefore as NSDictionary?, "the settings stay too")
        XCTAssertNil(devices.setup.pendingRestore)
        XCTAssertTrue(server.running)
        XCTAssertEqual(server.stops, 0)
        XCTAssertEqual(server.starts.count, starts)
        XCTAssertEqual(server.lastSetup?.serverPrivateKey, oldKey)
        XCTAssertEqual(devices.setup.serverPrivateKey, oldKey)
    }

    /// The settings go in before the start: Only share through a VPN on, with no VPN, starts with
    /// everyone paused.
    func testARestoreThatTurnsOnOnlyThroughAVPNStartsWithEveryonePaused() throws {
        _ = try sharing()
        XCTAssertTrue(session.restoreWireGuard(try otherBackup().setup, settings: vpnOnly()))
        XCTAssertTrue(session.blockedWithoutVPN)
        XCTAssertEqual(server.lastSetup?.peers.map(\.paused), [.byYou])
    }

    /// The add window's old code is gone, and the new one isn't let in until Add a device opens again.
    func testARestoreWhileTheAddWindowIsOpenLetsInNoCode() throws {
        _ = try sharing()
        session.openAddWindow()
        session.closeAddWindow() // its code still works for 10 minutes
        let oldReady = try XCTUnwrap(server.lastSetup?.ready)
        XCTAssertTrue(session.restoreWireGuard(try otherBackup().setup))
        XCTAssertNil(server.lastSetup?.ready)
        session.sampleTraffic()
        XCTAssertNil(server.lastSetup?.ready)
        XCTAssertFalse(session.addWindowOpen)
        session.openAddWindow()
        let ready = try XCTUnwrap(server.lastSetup?.ready)
        XCTAssertNotEqual(ready.publicKey, oldReady.publicKey)
    }

    /// The iPad is in the backup by its key, with where an older config pointed. Its config here
    /// points where Tether listens now, so it keeps that, and its row doesn't ask for a new config
    /// before it connects.
    func testADeviceKeptByKeyKeepsWhereItsConfigPointsHere() throws {
        var here = WireGuardSetup.new()
        let ipad = try XCTUnwrap(here.addPeer(name: "iPad", host: hotspot))
        makeSession(saved: here)
        address = hotspot
        session.syncWithHotspot()
        var backup = here
        backup.pointPeers([ipad.address], at: "2001:db8::9")
        XCTAssertTrue(session.restoreWireGuard(backup))
        let restored = try XCTUnwrap(session.wireGuardPeers.first)
        XCTAssertEqual(restored.host, hotspot)
        XCTAssertFalse(session.needsNewConfig(restored))
        XCTAssertEqual(try stored().peers.first?.host, hotspot, "saved so")
    }

    /// A Wi-Fi network can give the iPhone the hotspot's address: a device that connected there keeps
    /// what it had for the hotspot through a restore too.
    func testADeviceKeptByKeyKeepsWhatToPutBackForTheHotspot() throws {
        var here = WireGuardSetup.new()
        let ipad = try XCTUnwrap(here.addPeer(name: "iPad", host: "2001:db8::1"))
        here.pointPeers([ipad.address], at: hotspot, overWiFi: true)
        makeSession(saved: here)
        XCTAssertTrue(session.restoreWireGuard(here))
        let restored = try XCTUnwrap(session.wireGuardPeers.first)
        XCTAssertEqual(restored.host, hotspot)
        XCTAssertEqual(restored.onHotspot, "2001:db8::1")
    }

    /// A device kept by its key whose host isn't known here, saved before Tether kept it, keeps the
    /// backup's: that's the only one there is.
    func testADeviceWithNoHostHereKeepsTheBackups() throws {
        var here = WireGuardSetup.new()
        let ipad = try XCTUnwrap(here.addPeer(name: "iPad"))
        XCTAssertNil(ipad.host)
        makeSession(saved: here)
        var backup = here
        backup.pointPeers([ipad.address], at: "2001:db8::9")
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertEqual(session.wireGuardPeers.first?.host, "2001:db8::9")
        XCTAssertEqual(try stored().peers.first?.host, "2001:db8::9", "saved so")
    }

    // MARK: Checked again on Restore (#388)

    private func backupFile(_ setup: WireGuardSetup, settings: TetherBackup.Settings? = nil) -> TetherBackup {
        TetherBackup(setup: setup, settings: settings, made: now, app: "1.15.0 (812)")
    }

    /// The warning listed the iPad and the Pixel. Add a device closed 5 minutes before, and its code
    /// is claimed after the warning showed: Restore saves nothing, stops nothing, and hands back the
    /// new list, which a second Restore with it restores.
    func testADeviceAddedAfterTheWarningStopsTheRestore() throws {
        _ = try sharing()
        session.openAddWindow()
        session.closeAddWindow()
        let backup = backupFile(try otherBackup().setup, settings: vpnOnly())
        let shown = backup.cutOff(from: try XCTUnwrap(session.backupSetup))
        XCTAssertEqual(shown.map(\.name), ["iPad", "Pixel"])
        now += 5 * 60
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.count, 3, "claimed")
        let saved = secrets.data
        let settings = settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings") as NSDictionary?
        let result = session.restore(backup, cutOff: shown)
        let now = backup.cutOff(from: try XCTUnwrap(session.backupSetup))
        XCTAssertEqual(now.map(\.name), ["iPad", "Pixel", "Device"])
        XCTAssertEqual(result, .devicesChanged(now))
        XCTAssertEqual(secrets.data, saved, "nothing saved")
        XCTAssertEqual(settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings") as NSDictionary?, settings)
        XCTAssertEqual(server.stops, 0)
        XCTAssertTrue(server.running)
        XCTAssertNotEqual(server.lastSetup?.serverPrivateKey, backup.serverPrivateKey)
        XCTAssertEqual(session.restore(backup, cutOff: now), .restored)
        XCTAssertEqual(server.lastSetup?.serverPrivateKey, backup.serverPrivateKey)
    }

    /// A device that connected with the code since the server last read the handshakes counts too:
    /// Restore has the server read them first.
    func testADeviceConnectedSinceTheLastReadStopsTheRestore() throws {
        _ = try sharing()
        session.openAddWindow()
        let backup = backupFile(try otherBackup().setup)
        let shown = backup.cutOff(from: try XCTUnwrap(session.backupSetup))
        server.connectedUnread = [try XCTUnwrap(session.wireGuardReady).address]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.count, 2, "not read yet")
        guard case let .devicesChanged(now) = session.restore(backup, cutOff: shown) else { return XCTFail("restored") }
        XCTAssertEqual(now.map(\.name), ["iPad", "Pixel", "Device"])
        XCTAssertEqual(server.stops, 0)
    }

    /// The code is used while Add a device is open, and its claim can't be saved: the device isn't
    /// listed, so a restore now would cut it off without the warning naming it. Nothing is restored,
    /// and once the next read saves the claim, the new list names it.
    func testADeviceWhoseClaimCantBeSavedStopsTheRestore() throws {
        _ = try sharing()
        session.openAddWindow()
        let backup = backupFile(try otherBackup().setup)
        let shown = backup.cutOff(from: try XCTUnwrap(session.backupSetup))
        server.connectedUnread = [try XCTUnwrap(session.wireGuardReady).address]
        secrets.nextSavesFail = 1
        let saved = secrets.data
        XCTAssertEqual(session.restore(backup, cutOff: shown), .notSaved)
        XCTAssertEqual(secrets.data, saved, "nothing saved")
        XCTAssertEqual(server.stops, 0)
        XCTAssertNotEqual(server.lastSetup?.serverPrivateKey, backup.serverPrivateKey)
        XCTAssertEqual(session.wireGuardPeers.count, 2)
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.count, 3, "claimed")
        guard case let .devicesChanged(list) = session.restore(backup, cutOff: shown) else { return XCTFail("restored") }
        XCTAssertEqual(list.map(\.name), ["iPad", "Pixel", "Device"])
    }

    /// Add a device closed 10 minutes ago. Its code was used 2 seconds before then, which neither
    /// the server's read of the handshakes nor the watcher's end of the window has seen: Restore
    /// claims it before the code goes, so the new list names it.
    func testADeviceConnectedJustBeforeTheWindowEndedStopsTheRestore() throws {
        _ = try sharing()
        session.openAddWindow()
        session.closeAddWindow()
        let backup = backupFile(try otherBackup().setup)
        let shown = backup.cutOff(from: try XCTUnwrap(session.backupSetup))
        let ready = try XCTUnwrap(session.wireGuardReady)
        now += AddWindow.afterClose - 2
        server.connectedUnread = [ready.address]
        server.handshakes = [ready.address: now]
        now += 3
        XCTAssertFalse(session.addWindowOpen)
        guard case let .devicesChanged(list) = session.restore(backup, cutOff: shown) else { return XCTFail("restored") }
        XCTAssertEqual(list.map(\.name), ["iPad", "Pixel", "Device"])
        XCTAssertEqual(server.stops, 0)
    }

    /// A pause, or where a device's config points, changes on its own and isn't in the warning, so
    /// it doesn't count. A new name is in it, so it does.
    func testOnlyANameKeyOrReasonChangeStopsTheRestore() throws {
        let (ipad, _) = try sharing()
        let backup = backupFile(try otherBackup().setup)
        let shown = backup.cutOff(from: try XCTUnwrap(session.backupSetup))
        session.pauseWireGuardDevice(ipad.id)
        server.connected = [ipad.address]
        server.endpoints = [ipad.address: "172.20.10.4:5000"]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.first?.host, hotspot)
        XCTAssertEqual(backup.cutOff(from: try XCTUnwrap(session.backupSetup)), shown)
        session.renameWireGuardDevice(ipad.id, to: "Kitchen iPad")
        guard case let .devicesChanged(now) = session.restore(backup, cutOff: shown) else { return XCTFail("restored") }
        XCTAssertEqual(now.map(\.name), ["Kitchen iPad", "Pixel"])
        XCTAssertEqual(session.restore(backup, cutOff: now), .restored)
    }

    /// A device removed after the warning showed changes the list too: nothing is restored, and the
    /// new list leaves it out.
    func testADeviceRemovedAfterTheWarningStopsTheRestore() throws {
        let (_, pixel) = try sharing()
        let backup = backupFile(try otherBackup().setup)
        let shown = backup.cutOff(from: try XCTUnwrap(session.backupSetup))
        XCTAssertEqual(shown.map(\.name), ["iPad", "Pixel"])
        XCTAssertTrue(session.removeWireGuardDevice(pixel.id))
        let saved = secrets.data
        guard case let .devicesChanged(now) = session.restore(backup, cutOff: shown) else { return XCTFail("restored") }
        XCTAssertEqual(now.map(\.name), ["iPad"])
        XCTAssertEqual(secrets.data, saved, "nothing saved")
        XCTAssertEqual(server.stops, 0)
        XCTAssertEqual(session.restore(backup, cutOff: now), .restored)
    }

    /// The proxy turned on or off after the warning showed changes whether it's listed as turning
    /// off, so either way nothing is restored until the new list is confirmed.
    func testTheProxyToggledAfterTheWarningStopsTheRestore() throws {
        _ = try sharing()
        let backup = backupFile(try otherBackup().setup) // no proxy
        let shown = backup.cutOff(from: try XCTUnwrap(session.backupSetup))
        XCTAssertFalse(shown.contains { $0.reason == .proxyOff })
        XCTAssertTrue(session.setProxy(on: true))
        guard case let .devicesChanged(on) = session.restore(backup, cutOff: shown) else { return XCTFail("restored") }
        XCTAssertEqual(on.last, TetherBackup.CutOff(name: ProxyStatus.name, publicKey: nil, reason: .proxyOff))
        XCTAssertTrue(session.setProxy(on: false))
        guard case let .devicesChanged(off) = session.restore(backup, cutOff: on) else { return XCTFail("restored") }
        XCTAssertEqual(off, shown)
        XCTAssertEqual(server.stops, 0)
        XCTAssertEqual(session.restore(backup, cutOff: off), .restored)
    }

    /// While the setup can't be read, nothing is restored, and nothing says the list changed.
    func testARestoreWhileTheSetupCantBeReadIsNotSaved() throws {
        makeSession(locked: true)
        let backup = backupFile(try otherBackup().setup)
        XCTAssertEqual(session.restore(backup, cutOff: []), .notSaved)
        XCTAssertNil(secrets.data)
    }

    /// The proxy keeps this iPhone's id, so its count here goes on, and takes the backup's on, pause and limit.
    func testTheProxyKeepsThisIPhonesId() throws {
        _ = try sharing()
        XCTAssertTrue(session.setProxy(on: true))
        let here = try XCTUnwrap(session.proxy)
        var (backup, _) = try otherBackup()
        backup.turnProxy(on: true)
        backup.limitPeer(try XCTUnwrap(backup.proxy?.id), 7)
        backup.turnProxy(on: false)
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertEqual(session.proxy?.id, here.id)
        XCTAssertEqual(session.proxy?.on, false)
        XCTAssertEqual(session.proxy?.limit, 7)
    }

    /// Resumed over its 1 GB limit, the iPad comes back with the same limit and stays resumed. Back
    /// with 1.5 GB, a new limit, the resume doesn't hold for it and the next round pauses the iPad.
    func testARestoredLimitThatDiffersEndsAResumeOverTheOldOne() throws {
        let (ipad, _) = try sharing()
        XCTAssertTrue(session.setLimit(ipad.id, 1_000_000_000))
        server.peerTraffic = ["10.7.0.2": gigabytes(2)]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.first { $0.id == ipad.id }?.paused, .atLimit)
        session.resumeWireGuardDevice(ipad.id)
        XCTAssertTrue(session.overLimit(ipad.id))
        var backup = try XCTUnwrap(session.backupSetup)
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertTrue(session.overLimit(ipad.id), "the same limit")
        backup.limitPeer(ipad.id, 1_500_000_000)
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertFalse(session.overLimit(ipad.id))
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.first { $0.id == ipad.id }?.paused, .atLimit)
    }

    /// The same for the proxy, under this iPhone's id.
    func testARestoredProxyLimitThatDiffersEndsAResumeOverTheOldOne() throws {
        _ = try sharing()
        XCTAssertTrue(session.setProxy(on: true))
        let id = try XCTUnwrap(session.proxy?.id)
        XCTAssertTrue(session.setLimit(id, 1_000_000_000))
        server.proxyTraffic = gigabytes(2)
        session.sampleTraffic()
        XCTAssertEqual(session.proxy?.paused, .atLimit)
        session.resumeWireGuardDevice(id)
        XCTAssertTrue(session.overLimit(id))
        var (backup, _) = try otherBackup()
        backup.turnProxy(on: true)
        backup.limitPeer(try XCTUnwrap(backup.proxy?.id), 1_500_000_000)
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertFalse(session.overLimit(id))
    }

    /// A backup without a proxy leaves this iPhone's, off, so its count isn't counted again under a new id later.
    func testABackupWithoutAProxyTurnsThisOneOff() throws {
        _ = try sharing()
        XCTAssertTrue(session.setProxy(on: true))
        let here = try XCTUnwrap(session.proxy)
        XCTAssertTrue(session.restoreWireGuard(try otherBackup().setup))
        XCTAssertEqual(session.proxy?.id, here.id)
        XCTAssertEqual(session.proxy?.on, false)
        XCTAssertEqual(server.lastSetup?.proxy?.on, false)
    }

    /// The iPad goes on using data while the backup is saved: the server's last counters, read after
    /// it stops, still count for it.
    func testWhatADeviceUsesWhileTheRestoreIsSavedIsCounted() throws {
        let (ipad, _) = try sharing()
        server.peerTraffic = ["10.7.0.2": gigabytes(1)]
        session.sampleTraffic()
        let backup = try XCTUnwrap(session.backupSetup)
        secrets.whileSaving = { [unowned self] in server.peerTraffic = ["10.7.0.2": gigabytes(3)] }
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, gigabytes(3))
    }

    /// Stopped, what the server still carries is counted before it's dropped.
    func testARestoreWhileStoppedCountsWhatTheServerCarried() throws {
        let (ipad, _) = try sharing()
        address = nil
        session.syncWithHotspot()
        XCTAssertFalse(server.running)
        server.peerTraffic = ["10.7.0.2": gigabytes(1)]
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup)))
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, gigabytes(1))
    }

    /// Only once the saved setup was read, or can't be at all: with a locked Keychain the setup on
    /// screen is a placeholder, and a restore would overwrite one nobody can see.
    func testARestoreIsRefusedWhileTheSetupCantBeRead() throws {
        makeSession(locked: true)
        XCTAssertNil(session.backupSetup)
        XCTAssertFalse(session.restoreWireGuard(try otherBackup().setup))
        XCTAssertNil(secrets.data)
    }

    /// Nor over a setup this version can't read: a newer Tether may read it, so only Start over, with
    /// its warning, replaces it.
    func testARestoreIsRefusedOverAnUnreadableSetup() throws {
        let unreadable = Data("not a setup".utf8)
        makeSession(raw: unreadable)
        XCTAssertTrue(devices.needsReset)
        XCTAssertNil(session.backupSetup)
        XCTAssertFalse(session.restoreWireGuard(try otherBackup().setup))
        XCTAssertEqual(secrets.data, unreadable)
    }

    // MARK: The total limit (#512)

    /// Sharing with a 3 GB total limit, 4 GB through, so blocked, and then lifted.
    private func liftedTotal() throws {
        _ = try sharing()
        XCTAssertTrue(session.setTotalLimit(3_000_000_000))
        server.totals = gigabytes(4)
        session.sampleTraffic()
        XCTAssertTrue(session.totalBlocked)
        XCTAssertTrue(session.liftTotalLimit(3_000_000_000, in: session.period))
    }

    private func allKeptOut(_ setup: WireGuardSetup?) -> Bool {
        setup?.peers.allSatisfy { $0.paused != nil } == true
    }

    private func restore(_ backup: TetherBackup, file: StaticString = #filePath, line: UInt = #line) throws {
        let shown = backup.cutOff(from: try XCTUnwrap(session.backupSetup))
        XCTAssertEqual(session.restore(backup, cutOff: shown), .restored, file: file, line: line)
    }

    /// The backup of this iPhone, with `limit` as the total, nil for explicitly off.
    private func backupWithTotal(_ limit: UInt64?) throws -> TetherBackup {
        var backup = backupFile(try XCTUnwrap(session.backupSetup))
        backup.totalLimit = TetherBackup.TotalLimit(bytes: limit)
        return backup
    }

    func testABackupFromBeforeTheTotalLimitKeepsItAndItsLift() throws {
        try liftedTotal()
        var old = try backupWithTotal(nil)
        old.totalLimit = nil
        try restore(old)
        XCTAssertEqual(session.totalLimit, 3_000_000_000)
        XCTAssertTrue(session.totalLifted)
        XCTAssertFalse(session.totalBlocked)
        XCTAssertEqual(session.totalUsage.thisMonth, gigabytes(4), "a restore counts nothing over")
    }

    func testABackupWithTheTotalLimitOffTurnsItOff() throws {
        _ = try sharing()
        XCTAssertTrue(session.setTotalLimit(3_000_000_000))
        server.totals = gigabytes(4)
        session.sampleTraffic()
        XCTAssertTrue(allKeptOut(server.lastSetup))
        try restore(try backupWithTotal(nil))
        XCTAssertNil(session.totalLimit)
        XCTAssertFalse(session.totalBlocked)
        XCTAssertNil(server.lastSetup?.peers.first?.paused)
        XCTAssertEqual(session.totalUsage.thisMonth, gigabytes(4))
    }

    /// The same amount keeps the lift. Another one ends it, for good: back to the first isn't lifted.
    func testARestoredTotalLimitThatDiffersEndsTheLift() throws {
        try liftedTotal()
        try restore(try backupWithTotal(3_000_000_000))
        XCTAssertTrue(session.totalLifted)
        try restore(try backupWithTotal(3_500_000_000))
        XCTAssertFalse(session.totalLifted)
        XCTAssertTrue(session.totalBlocked)
        XCTAssertTrue(allKeptOut(server.setups.last))
        try restore(try backupWithTotal(3_000_000_000))
        XCTAssertTrue(session.totalBlocked)
        XCTAssertTrue(session.liftTotalLimit(3_000_000_000, in: session.period))
        try restore(try backupWithTotal(100_000_000_000)) // far from it, so nothing marked over the lift
        try restore(try backupWithTotal(3_000_000_000))
        XCTAssertTrue(session.totalBlocked)
    }

    func testARestoreWithTheHotspotOffEndsTheBlockAtOnce() throws {
        _ = try sharing()
        XCTAssertTrue(session.setTotalLimit(3_000_000_000))
        server.totals = gigabytes(4)
        session.sampleTraffic()
        address = nil
        session.syncWithHotspot()
        XCTAssertTrue(session.totalBlocked)
        try restore(try backupWithTotal(nil))
        XCTAssertFalse(session.totalBlocked)
    }

    /// What the server carried while the backup was saved counts, and blocks the restored devices
    /// from the start. A lift later, once the record has gone, lets them through.
    func testWhatsUsedWhileTheRestoreIsSavedCountsForTheTotal() throws {
        _ = try sharing()
        XCTAssertTrue(session.setTotalLimit(3_000_000_000))
        server.totals = gigabytes(1)
        session.sampleTraffic()
        let backup = try XCTUnwrap(session.backupSetup)
        secrets.whileSaving = { [unowned self] in server.totals = gigabytes(3) }
        XCTAssertTrue(session.restoreWireGuard(backup))
        secrets.whileSaving = {}
        XCTAssertEqual(session.totalUsage.thisMonth, gigabytes(3))
        XCTAssertTrue(session.totalBlocked)
        XCTAssertTrue(allKeptOut(server.setups.last))
        now += 60
        session.watch()
        XCTAssertNil(try stored().pendingRestore)
        XCTAssertTrue(session.liftTotalLimit(3_000_000_000, in: session.period))
        XCTAssertNil(server.lastSetup?.peers.first?.paused)
    }

    /// Cut off after the Keychain write, with the Keychain locked at the next launch: the restore
    /// finishes once it unlocks, the old lift goes, and the first start keeps everyone out.
    func testACutOffRestoreOfATotalLimitFinishesBeforeTheStart() throws {
        try liftedTotal()
        session.saveUsage()
        let usage = try XCTUnwrap(usageDefaults.persistentDomain(forName: "BackupRestoreTests.usage"))
        try restore(try backupWithTotal(3_500_000_000))
        usageDefaults.setPersistentDomain(usage, forName: "BackupRestoreTests.usage")
        settingsDefaults.removeObject(forKey: WireGuardSetup.PendingRestore.appliedKey)
        XCTAssertTrue(MonthlyUsage.load(from: usageDefaults).totalMarked(\.lifted, for: 3_000_000_000, at: now, calendar: calendar))
        secrets.failing = true
        launch()
        secrets.failing = false
        session.syncWithHotspot()
        XCTAssertFalse(MonthlyUsage.load(from: usageDefaults).totalMarked(\.lifted, for: 3_000_000_000, at: now, calendar: calendar), "saved")
        XCTAssertEqual(session.totalLimit, 3_500_000_000)
        XCTAssertTrue(session.totalBlocked)
        XCTAssertTrue(allKeptOut(server.setups.first))
    }

    /// A restore that ran through, then a reset, the limit reached again and lifted: a launch after
    /// that only clears the record, and the lift holds.
    func testTheLaunchAfterARestoreKeepsALaterLiftOfTheTotal() throws {
        _ = try sharing()
        try restore(try backupWithTotal(3_000_000_000))
        XCTAssertNotNil(try stored().pendingRestore)
        now += 40 * 24 * 3600
        server.totals = gigabytes(4)
        session.sampleTraffic()
        XCTAssertTrue(session.liftTotalLimit(3_000_000_000, in: session.period))
        launch()
        session.watch()
        XCTAssertTrue(session.totalLifted)
        XCTAssertFalse(session.totalBlocked)
    }

    /// A record from before it says nothing of the total's marks.
    func testARecordFromBeforeTheTotalLimitIsStillRead() throws {
        var here = WireGuardSetup.new()
        _ = try XCTUnwrap(here.addPeer(name: "iPad"))
        here.pendingRestore = WireGuardSetup.PendingRestore(restoredAt: now, settings: vpnOnly(), clearTotalMarks: true)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(here)) as? [String: Any])
        var record = try XCTUnwrap(json["pendingRestore"] as? [String: Any])
        XCTAssertNotNil(record.removeValue(forKey: "clearTotalMarks"))
        json["pendingRestore"] = record
        let saved = InMemorySecrets()
        saved.data = try JSONSerialization.data(withJSONObject: json)
        XCTAssertEqual(try XCTUnwrap(WireGuardDevices(secrets: saved).setup.pendingRestore).clearTotalMarks, false)
    }

    // MARK: A restore cut off (#388)

    /// The record is saved with the setup, in one write, and goes only when it's cleared.
    func testTheRecordIsSavedWithTheSetupAndClearedOnItsOwn() throws {
        let saved = InMemorySecrets()
        let devices = WireGuardDevices(secrets: saved)
        let pending = WireGuardSetup.PendingRestore(restoredAt: now, settings: vpnOnly(), clearMarks: [UUID()])
        let backup = try otherBackup().setup
        try devices.restore(backup, pending: pending)
        var stored = try JSONDecoder().decode(WireGuardSetup.self, from: try XCTUnwrap(saved.data))
        XCTAssertEqual(stored.pendingRestore, pending)
        XCTAssertEqual(stored.peers, backup.peers)
        XCTAssertTrue(devices.rename(backup.peers[0].id, to: "Mac"))
        stored = try JSONDecoder().decode(WireGuardSetup.self, from: try XCTUnwrap(saved.data))
        XCTAssertEqual(stored.pendingRestore, pending, "a later save keeps it")
        XCTAssertTrue(devices.clearPendingRestore())
        stored = try JSONDecoder().decode(WireGuardSetup.self, from: try XCTUnwrap(saved.data))
        XCTAssertNil(stored.pendingRestore)
        XCTAssertEqual(stored.peers.map(\.name), ["Mac"])
        XCTAssertFalse(devices.clearPendingRestore(), "nothing to clear")
    }

    /// The record keeps the settings as they'd be saved: an unknown choice as the default, an unknown
    /// notification kind left out.
    func testTheRecordKeepsTheSettingsAsTheydBeSaved() throws {
        _ = try sharing()
        let settings = TetherBackup.Settings(dns: "fromANewerTether", notify: ["closed": false, "fromANewerTether": true])
        XCTAssertTrue(session.restoreWireGuard(try otherBackup().setup, settings: settings))
        let pending = try XCTUnwrap(try stored().pendingRestore)
        XCTAssertEqual(pending.settings?.dns, DNSChoice.default.rawValue)
        XCTAssertEqual(pending.settings?.notify, ["closed": false])
    }

    /// The iPad was resumed over its 1 GB limit. A backup gives it 1.5 GB and turns on Only share
    /// through a VPN, keeps the local networks out and picks Quad9. Tether stops right after the
    /// Keychain write, before UserDefaults keeps any of it. The next launch finishes the restore before
    /// anything starts: the settings, the resume gone and saved, and the first start keeping everyone
    /// out without a VPN, with the local networks blocked and lookups to Quad9.
    func testARestoreCutOffAfterTheKeychainWriteFinishesAtTheNextLaunch() throws {
        let (ipad, _) = try cutOffRestore()
        XCTAssertEqual(session.wireGuardPeers.first { $0.id == ipad.id }?.limit, 1_500_000_000)
        XCTAssertTrue(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertFalse(LocalNetworks.allowed(in: settingsDefaults))
        XCTAssertEqual(DNSChoice.saved(in: settingsDefaults), .quad9)
        XCTAssertFalse(session.overLimit(ipad.id))
        XCTAssertFalse(MonthlyUsage.load(from: usageDefaults).resumedOver(ipad.id, at: now, calendar: calendar), "saved")
        XCTAssertTrue(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(server.starts.count, 1)
        XCTAssertTrue(session.blockedWithoutVPN)
        XCTAssertEqual(server.setups.first?.peers.map(\.paused), [.byYou, .byYou])
        XCTAssertEqual(server.lastBlockLocal, true)
        XCTAssertEqual(server.lastDNS, .servers(["9.9.9.9", "149.112.112.112"]))
    }

    /// The launch that finished it noted so. The one after clears the record a minute later, and a
    /// setting changed in between stays as it was changed.
    func testTheLaunchAfterAFinishedRestoreClearsItAndKeepsALaterChange() throws {
        _ = try cutOffRestore()
        XCTAssertNotNil(try stored().pendingRestore, "cleared only a minute later")
        settingsDefaults.set(false, forKey: HotspotSession.onlyThroughVPNKey)
        log = []
        launch()
        now += 60
        session.watch()
        XCTAssertNil(try stored().pendingRestore)
        XCTAssertFalse(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertFalse(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
    }

    /// A restore that ran through: after the next launch the record is only cleared, so a setting
    /// changed since, or a resume over the new limit, stays.
    func testTheLaunchAfterARestoreKeepsWhatChangedSince() throws {
        let (ipad, _) = try sharing()
        var backup = try XCTUnwrap(session.backupSetup)
        backup.limitPeer(ipad.id, 1_000_000_000)
        XCTAssertTrue(session.restoreWireGuard(backup, settings: vpnOnly()))
        XCTAssertNotNil(try stored().pendingRestore)
        settingsDefaults.set(false, forKey: HotspotSession.onlyThroughVPNKey)
        server.peerTraffic = ["10.7.0.2": gigabytes(2)]
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.first { $0.id == ipad.id }?.paused, .atLimit)
        session.resumeWireGuardDevice(ipad.id)
        XCTAssertTrue(session.overLimit(ipad.id))
        session.saveUsage()
        log = []
        launch()
        now += 60
        session.watch()
        XCTAssertNil(try stored().pendingRestore)
        XCTAssertFalse(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertTrue(session.overLimit(ipad.id))
        XCTAssertFalse(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
    }

    /// Locked at launch, as after a restart: nothing is finished and nothing starts. Once the Keychain
    /// unlocks, the round that reads the setup finishes the restore before its start.
    func testACutOffRestoreFinishesWhenTheKeychainUnlocksBeforeTheStart() throws {
        let (ipad, _) = try cutOffRestore(locked: true)
        XCTAssertFalse(devices.loaded)
        XCTAssertFalse(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        address = hotspot
        session.syncWithHotspot()
        XCTAssertEqual(server.starts, [])
        secrets.failing = false
        session.syncWithHotspot()
        XCTAssertTrue(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertFalse(session.overLimit(ipad.id))
        XCTAssertEqual(server.starts.count, 1)
        XCTAssertEqual(server.setups.first?.peers.map(\.paused), [.byYou, .byYou])
        XCTAssertEqual(server.lastBlockLocal, true)
        XCTAssertEqual(server.lastDNS, .servers(["9.9.9.9", "149.112.112.112"]))
    }

    /// Only share through a VPN was on with no VPN, and the backup turns it off. Cut off, then a launch
    /// off screen with the Keychain locked, as after a restart: everyone is kept out by the old
    /// setting. The round that reads the setup once it unlocks finishes the restore, and its start
    /// lets everyone in.
    func testACutOffRestoreThatTurnsOffOnlyThroughAVPNLetsEveryoneInOnceUnlockedOffScreen() throws {
        settingsDefaults.set(true, forKey: HotspotSession.onlyThroughVPNKey)
        _ = try sharing()
        XCTAssertTrue(session.blockedWithoutVPN)
        let settings = try XCTUnwrap(settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings"))
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup), settings: TetherBackup.Settings(onlyThroughVPN: false)))
        settingsDefaults.setPersistentDomain(settings, forName: "BackupRestoreTests.settings")
        secrets.failing = true
        sceneActive = false
        launch()
        session.watch()
        XCTAssertTrue(session.blockedWithoutVPN)
        XCTAssertEqual(server.starts, [])
        secrets.failing = false
        session.watch()
        XCTAssertFalse(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertFalse(session.blockedWithoutVPN)
        XCTAssertEqual(server.starts.count, 1)
        XCTAssertEqual(server.setups.first?.peers.map(\.paused), [nil, nil])
    }

    /// A restore that ran through clears its record on a round a minute later, once the note has
    /// reached the disk, so a launch weeks later with the defaults gone (deleted and installed again,
    /// which keeps the Keychain) doesn't apply the backup's settings over what changed since.
    func testARestoreClearsItsRecordAMinuteAfterItFinished() throws {
        _ = try sharing()
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup), settings: vpnOnly()))
        now += 59
        session.watch()
        XCTAssertNotNil(try stored().pendingRestore, "the note may not be on disk yet")
        now += 1
        session.watch()
        XCTAssertNil(try stored().pendingRestore)
        settingsDefaults.set(false, forKey: HotspotSession.onlyThroughVPNKey)
        settingsDefaults.removePersistentDomain(forName: "BackupRestoreTests.settings")
        log = []
        launch()
        XCTAssertFalse(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertFalse(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
    }

    /// Also a restore finished at launch: a round a minute later clears it.
    func testACutOffRestoreFinishedAtLaunchClearsItsRecordAMinuteLater() throws {
        _ = try cutOffRestore()
        session.watch()
        XCTAssertNotNil(try stored().pendingRestore)
        now += 60
        session.watch()
        XCTAssertNil(try stored().pendingRestore)
        XCTAssertTrue(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
    }

    /// Tether stops after the usage is saved and before the note: the next launch finishes it again,
    /// which gives what finishing it once did.
    func testARestoreCutOffBeforeTheNoteFinishesTheSameAgain() throws {
        let (ipad, _) = try sharing()
        var backup = try XCTUnwrap(session.backupSetup)
        backup.limitPeer(ipad.id, 1_500_000_000)
        XCTAssertTrue(session.restoreWireGuard(backup, settings: TetherBackup.Settings(onlyThroughVPN: true, resetDay: 15)))
        let reset = session.nextReset
        let period = session.period
        let usage = MonthlyUsage.load(from: usageDefaults)
        let settings = settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings")
        settingsDefaults.removeObject(forKey: WireGuardSetup.PendingRestore.appliedKey)
        now += 3600
        log = []
        launch()
        XCTAssertTrue(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
        XCTAssertEqual(session.nextReset, reset)
        XCTAssertEqual(session.period, period)
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults), usage)
        XCTAssertEqual(settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings") as NSDictionary?, settings as NSDictionary?)
    }

    /// A restore that ran through, a setting changed since, then a launch with the Keychain locked:
    /// once it unlocks the record goes a minute later and the change stays.
    func testALockedLaunchAfterAFinishedRestoreKeepsALaterChange() throws {
        _ = try sharing()
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup), settings: vpnOnly()))
        settingsDefaults.set(false, forKey: HotspotSession.onlyThroughVPNKey)
        secrets.failing = true
        log = []
        launch()
        session.watch()
        XCTAssertNotNil(try stored().pendingRestore)
        secrets.failing = false
        session.watch()
        XCTAssertNotNil(try stored().pendingRestore)
        now += 60
        session.watch()
        XCTAssertNil(try stored().pendingRestore)
        XCTAssertFalse(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertFalse(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
    }

    /// A record that can't be cleared stays, and nothing is applied again: a later round tries again,
    /// and so would one after the next launch.
    func testARecordThatCantBeClearedStaysWithoutApplyingAgain() throws {
        _ = try sharing()
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup), settings: vpnOnly()))
        settingsDefaults.set(false, forKey: HotspotSession.onlyThroughVPNKey)
        secrets.savesFail = true
        log = []
        launch()
        XCTAssertNotNil(try stored().pendingRestore)
        now += 60
        session.watch()
        XCTAssertNotNil(try stored().pendingRestore)
        XCTAssertFalse(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        secrets.savesFail = false
        now += 60
        session.watch()
        XCTAssertNil(try stored().pendingRestore)
        XCTAssertFalse(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertFalse(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
    }

    /// A clear that fails is tried again a minute later, not at every round.
    func testARecordThatCantBeClearedIsTriedAgainAMinuteLater() throws {
        _ = try sharing()
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup), settings: vpnOnly()))
        secrets.savesFail = true
        now += 60
        let tries = secrets.tries
        session.watch()
        XCTAssertEqual(secrets.tries, tries + 1)
        now += 59
        session.watch()
        XCTAssertEqual(secrets.tries, tries + 1, "not before a minute")
        now += 1
        session.watch()
        XCTAssertEqual(secrets.tries, tries + 2)
        XCTAssertNotNil(try stored().pendingRestore)
    }

    /// A launch right after a restore that ran through, as after a crash, reads the note back, which
    /// doesn't say it's on disk: the record stays until a round a minute later.
    func testALaunchRightAfterARestoreKeepsTheRecordAMinute() throws {
        _ = try sharing()
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup), settings: vpnOnly()))
        now += 1
        launch()
        session.watch()
        XCTAssertNotNil(try stored().pendingRestore)
        now += 59
        session.watch()
        XCTAssertNotNil(try stored().pendingRestore)
        now += 1
        session.watch()
        XCTAssertNil(try stored().pendingRestore)
    }

    /// The backup moves the reset day from the 1st to the 10th on January 15: the period from January
    /// 1 runs to February 10. Cut off before UserDefaults keeps any of it, then launched again on
    /// February 3, past the old reset: the change counts from the restore, not from the launch, so the
    /// period and the iPad's use go on, and a device at its limit doesn't get another month.
    func testARestoreCutOffAcrossAResetMovesTheResetDayFromTheRestore() throws {
        let (ipad, _) = try sharing()
        server.peerTraffic = ["10.7.0.2": gigabytes(2)]
        session.sampleTraffic()
        session.saveUsage()
        let usage = try XCTUnwrap(usageDefaults.persistentDomain(forName: "BackupRestoreTests.usage"))
        let settings = settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings") ?? [:]
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup), settings: TetherBackup.Settings(resetDay: 10)))
        let period = session.period
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, gigabytes(2))
        usageDefaults.setPersistentDomain(usage, forName: "BackupRestoreTests.usage")
        settingsDefaults.setPersistentDomain(settings, forName: "BackupRestoreTests.settings")
        now += 19 * 86_400
        log = []
        launch()
        XCTAssertTrue(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
        XCTAssertEqual(session.period, period)
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, gigabytes(2))
    }

    /// The usage a restore saves has none of the devices it removed: one restored again before the
    /// next save, by a restore cut off, would start with what it used before.
    func testTheUsageARestoreSavesLeavesOutTheDevicesItRemoved() throws {
        let (ipad, _) = try sharing()
        server.peerTraffic = ["10.7.0.2": gigabytes(2)]
        session.sampleTraffic()
        session.saveUsage()
        XCTAssertTrue(session.restoreWireGuard(try otherBackup().setup))
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).of(ipad.id, at: now, calendar: calendar).thisMonth, TrafficTotals())
    }

    /// The iPad used 2 GB, saved, then was removed, which drops its count only in memory until the
    /// next save. A restore brings it back and is cut off right after the Keychain write, before
    /// UserDefaults keeps any of it, so the 2 GB are still on disk: the next launch starts it at
    /// zero, as the restore would have.
    func testARemovedDeviceRestoredByACutOffRestoreStartsAtZero() throws {
        let (ipad, _) = try sharing()
        server.peerTraffic = ["10.7.0.2": gigabytes(2)]
        session.sampleTraffic()
        session.saveUsage()
        let backup = try XCTUnwrap(session.backupSetup)
        XCTAssertTrue(session.removeWireGuardDevice(ipad.id))
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).of(ipad.id, at: now, calendar: calendar).thisMonth, gigabytes(2))
        let usage = try XCTUnwrap(usageDefaults.persistentDomain(forName: "BackupRestoreTests.usage"))
        let settings = settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings") ?? [:]
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, TrafficTotals())
        usageDefaults.setPersistentDomain(usage, forName: "BackupRestoreTests.usage")
        settingsDefaults.setPersistentDomain(settings, forName: "BackupRestoreTests.settings")
        log = []
        launch()
        XCTAssertTrue(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, TrafficTotals())
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).of(ipad.id, at: now, calendar: calendar).thisMonth, TrafficTotals(), "saved")
    }

    /// The restore that brought the iPad back ran through, and the iPad used 1 GB since: the next
    /// launch, with the record still there, keeps it. Only a restore cut off starts it at zero.
    func testTheLaunchAfterARestoreKeepsWhatARestoredDeviceUsedSince() throws {
        let (ipad, _) = try sharing()
        server.peerTraffic = ["10.7.0.2": gigabytes(2)]
        session.sampleTraffic()
        session.saveUsage()
        let backup = try XCTUnwrap(session.backupSetup)
        XCTAssertTrue(session.removeWireGuardDevice(ipad.id))
        XCTAssertTrue(session.restoreWireGuard(backup))
        server.peerTraffic = ["10.7.0.2": gigabytes(1)]
        session.sampleTraffic()
        session.saveUsage()
        XCTAssertNotNil(try stored().pendingRestore)
        log = []
        launch()
        XCTAssertFalse(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, gigabytes(1))
    }

    /// The backup moves the reset day from the 1st to the 15th at 22:00 on January 14 in Honolulu: the
    /// period from January 1 ends the next day. Cut off before UserDefaults keeps any of it, then
    /// launched again in UTC, where the restore was already on the 15th: the change counts from the
    /// restore's day where it was made, so the period still ends on January 15, not February 15.
    func testARestoreCutOffFinishedInAnotherTimeZoneCountsFromTheDayItWasMade() throws {
        let honolulu = try XCTUnwrap(TimeZone(identifier: "Pacific/Honolulu"))
        calendar.timeZone = honolulu
        _ = try sharing()
        let usage = usageDefaults.persistentDomain(forName: "BackupRestoreTests.usage") ?? [:]
        let settings = settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings") ?? [:]
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup), settings: TetherBackup.Settings(resetDay: 15)))
        let reset = session.nextReset
        usageDefaults.setPersistentDomain(usage, forName: "BackupRestoreTests.usage")
        settingsDefaults.setPersistentDomain(settings, forName: "BackupRestoreTests.settings")
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        log = []
        launch()
        XCTAssertTrue(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
        var there = calendar
        there.timeZone = honolulu
        XCTAssertEqual(MonthlyUsage.load(from: usageDefaults).nextReset(at: now, calendar: there), reset)
    }

    /// The backup moves the reset day from the 1st to the 10th on January 15, and Tether stops after
    /// the setting is saved, before the usage. Launched again on February 3 with the Keychain locked,
    /// as after a restart, and the hotspot on: the rounds before it unlocks leave the reset day alone,
    /// so the restore, finished once it unlocks, counts the change from January 15, and the period
    /// from January 1 and the iPad's use go on.
    func testALockedLaunchLeavesTheResetDayToTheCutOffRestore() throws {
        let (ipad, _) = try sharing()
        server.peerTraffic = ["10.7.0.2": gigabytes(2)]
        session.sampleTraffic()
        session.saveUsage()
        let usage = try XCTUnwrap(usageDefaults.persistentDomain(forName: "BackupRestoreTests.usage"))
        XCTAssertTrue(session.restoreWireGuard(try XCTUnwrap(session.backupSetup), settings: TetherBackup.Settings(resetDay: 10)))
        let period = session.period
        usageDefaults.setPersistentDomain(usage, forName: "BackupRestoreTests.usage")
        settingsDefaults.removeObject(forKey: WireGuardSetup.PendingRestore.appliedKey)
        XCTAssertEqual(ResetDay.saved(in: settingsDefaults).day, 10)
        now += 19 * 86_400
        secrets.failing = true
        sceneActive = false
        log = []
        launch()
        session.watch()
        XCTAssertEqual(server.starts, [])
        secrets.failing = false
        session.watch()
        XCTAssertTrue(log.contains("WireGuard: finishing a restore that was cut off"), "\(log)")
        XCTAssertEqual(session.period, period)
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, gigabytes(2))
    }

    /// The iPad and the Pixel sharing, the iPad resumed over its 1 GB limit and that saved, with the
    /// local networks open. Then a restore of the same devices, the iPad's limit 1.5 GB and
    /// `vpnOnly()`, cut off right after the Keychain write: UserDefaults is put back as it was before,
    /// and Tether launches again over what the Keychain holds.
    private func cutOffRestore(locked: Bool = false) throws -> (ipad: WireGuardSetup.Peer, pixel: WireGuardSetup.Peer) {
        settingsDefaults.set(true, forKey: LocalNetworks.key)
        let (ipad, pixel) = try sharing()
        XCTAssertTrue(session.setLimit(ipad.id, 1_000_000_000))
        server.peerTraffic = ["10.7.0.2": gigabytes(2)]
        session.sampleTraffic()
        session.resumeWireGuardDevice(ipad.id)
        session.saveUsage()
        XCTAssertTrue(MonthlyUsage.load(from: usageDefaults).resumedOver(ipad.id, at: now, calendar: calendar))
        let usage = try XCTUnwrap(usageDefaults.persistentDomain(forName: "BackupRestoreTests.usage"))
        let settings = try XCTUnwrap(settingsDefaults.persistentDomain(forName: "BackupRestoreTests.settings"))
        var backup = try XCTUnwrap(session.backupSetup)
        backup.limitPeer(ipad.id, 1_500_000_000)
        XCTAssertTrue(session.restoreWireGuard(backup, settings: vpnOnly()))
        usageDefaults.setPersistentDomain(usage, forName: "BackupRestoreTests.usage")
        settingsDefaults.setPersistentDomain(settings, forName: "BackupRestoreTests.settings")
        XCTAssertFalse(settingsDefaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertNotNil(try stored().pendingRestore)
        secrets.failing = locked
        log = []
        launch()
        return (ipad, pixel)
    }
}

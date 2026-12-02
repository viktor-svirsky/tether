import XCTest
@testable import TetherCore

/// Restoring a backup (#372) into the saved setup and the running session, with the fakes: the server
/// stops once and starts once with the backup's key, the old run's counts don't leak into the
/// restored devices, and a restore that can't be saved changes nothing. The file itself is in BackupTests.
@MainActor
final class BackupRestoreTests: XCTestCase {
    private let hotspot = "172.20.10.1"
    private var server: FakeServer!
    private var secrets: FlakySecrets!
    private var devices: WireGuardDevices!
    private var session: HotspotSession!
    private var address: String?
    private var vpn: String?
    private var onlyThroughVPN = false
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var log: [String] = []
    private let usageDefaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "BackupRestoreTests.usage")!
        defaults.removePersistentDomain(forName: "BackupRestoreTests.usage")
        return defaults
    }()

    override func setUp() {
        super.setUp()
        usageDefaults.removePersistentDomain(forName: "BackupRestoreTests.usage")
    }

    /// `saved` is what the Keychain holds at launch, `raw` bytes in its place.
    private func makeSession(saved: WireGuardSetup? = nil, raw: Data? = nil, locked: Bool = false) {
        server = FakeServer()
        secrets = FlakySecrets()
        secrets.failing = locked
        secrets.data = raw ?? saved.flatMap { try? JSONEncoder().encode($0) }
        devices = WireGuardDevices(secrets: secrets)
        session = HotspotSession(devices: devices, server: server, keepAlive: FakeSound(), page: FakePage(), sceneActive: true,
                                 hotspotAddress: { [unowned self] in address }, usageDefaults: usageDefaults,
                                 now: { [unowned self] in now },
                                 internetVPN: { [unowned self] in Interfaces.Reading(vpn: vpn) },
                                 onlyThroughVPN: { [unowned self] in onlyThroughVPN },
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
        secrets.savesFail = true
        var applied = false
        XCTAssertFalse(session.restoreWireGuard(try otherBackup().setup) { applied = true })
        XCTAssertFalse(applied, "the settings stay too")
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
        XCTAssertTrue(session.restoreWireGuard(try otherBackup().setup) { self.onlyThroughVPN = true })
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
}

import XCTest
@testable import TetherCore

/// What each device used each day (#348): the days it's filed under, the file it's kept in, and what
/// the session feeds it, from the same reads as `MonthlyUsage`.
@MainActor
final class UsageHistoryTests: XCTestCase {
    private let newYork = TimeZone(identifier: "America/New_York")!
    private let ipad = UUID(), mac = UUID()
    private var directory: URL!
    private var log: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("UsageHistoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { [directory] in
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory!.path)
            try? FileManager.default.removeItem(at: directory!)
        }
        usageDefaults.removePersistentDomain(forName: "UsageHistoryTests")
    }

    private var url: URL { directory.appendingPathComponent("usage-history.json") }
    private var aside: URL { directory.appendingPathComponent("usage-history.damaged.json") }

    private func store() -> UsageHistoryStore { UsageHistoryStore(url: url) { [unowned self] in log.append($0) } }

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func t(_ up: UInt64, _ down: UInt64) -> TrafficTotals { TrafficTotals(bytesUp: up, bytesDown: down) }

    /// Each day's bytes, like "2026-11-10 10/100", oldest first.
    private func days(_ store: UsageHistoryStore, _ id: UUID) -> [String]? {
        store.history?.days(of: id).map { "\($0.day) \($0.used.bytesUp)/\($0.used.bytesDown)" }
    }

    /// What a relaunch reads from the file.
    private func saved(_ id: UUID) -> [String]? { days(store(), id) }

    private func setPermissions(_ mode: Int, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    // MARK: The days

    func testEachDeviceAddsUpByDay() {
        let store = store()
        store.add(t(1, 10), to: ipad, name: "iPad", at: date("2026-11-11T12:00:00-05:00"), in: newYork)
        store.add(t(2, 20), to: ipad, name: "iPad", at: date("2026-11-10T09:00:00-05:00"), in: newYork)
        store.add(t(3, 30), to: ipad, name: "iPad", at: date("2026-11-10T10:00:00-05:00"), in: newYork)
        store.add(t(4, 40), to: mac, name: "Mac", at: date("2026-11-10T10:00:00-05:00"), in: newYork)
        XCTAssertEqual(days(store, ipad), ["2026-11-10 5/50", "2026-11-11 1/10"])
        XCTAssertEqual(days(store, mac), ["2026-11-10 4/40"])
        XCTAssertEqual(days(store, UUID()), [], "never seen")
    }

    /// By day, then name, then id, so an export comes out the same each time. Two devices with one
    /// name stay two.
    func testRowsAreInOneOrderAndDevicesWithOneNameStayApart() {
        let store = store()
        let a = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!, b = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        let day1 = date("2026-11-10T12:00:00-05:00"), day2 = date("2026-11-11T12:00:00-05:00")
        store.add(t(0, 5), to: a, name: "iPad", at: day2, in: newYork)
        store.add(t(0, 1), to: mac, name: "Mac", at: day1, in: newYork)
        store.add(t(0, 3), to: b, name: "iPad", at: day1, in: newYork)
        store.add(t(0, 2), to: a, name: "iPad", at: day1, in: newYork)
        XCTAssertEqual(store.history?.rows, [
            UsageHistory.Row(day: "2026-11-10", device: mac, name: "Mac", used: t(0, 1)),
            UsageHistory.Row(day: "2026-11-10", device: a, name: "iPad", used: t(0, 2)),
            UsageHistory.Row(day: "2026-11-10", device: b, name: "iPad", used: t(0, 3)),
            UsageHistory.Row(day: "2026-11-11", device: a, name: "iPad", used: t(0, 5)),
        ])
    }

    /// The day on the iPhone's calendar where it is: midnight there, not in UTC, on the days the
    /// clocks change too, and a flight west across midnight adds to the day it goes back to.
    func testTheDayIsTheLocalOne() {
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let cases: [(at: String, zone: TimeZone, day: String, line: UInt)] = [
            ("2026-11-10T23:59:59-05:00", newYork, "2026-11-10", #line),
            ("2026-11-11T00:00:00-05:00", newYork, "2026-11-11", #line),
            ("2026-03-08T00:30:00-05:00", newYork, "2026-03-08", #line), // 23 hours long
            ("2026-03-08T23:30:00-04:00", newYork, "2026-03-08", #line),
            ("2026-03-09T00:00:00-04:00", newYork, "2026-03-09", #line),
            ("2026-11-01T01:30:00-04:00", newYork, "2026-11-01", #line), // 25 hours long, 1:30 twice
            ("2026-11-01T01:30:00-05:00", newYork, "2026-11-01", #line),
            ("2026-11-01T23:59:59-05:00", newYork, "2026-11-01", #line),
            ("2026-11-10T16:00:00Z", tokyo, "2026-11-11", #line),
            ("2026-11-10T16:00:00Z", newYork, "2026-11-10", #line),
        ]
        for c in cases {
            let store = UsageHistoryStore(url: nil)
            store.add(t(1, 1), to: ipad, name: "iPad", at: date(c.at), in: c.zone)
            XCTAssertEqual(days(store, ipad), ["\(c.day) 1/1"], line: c.line)
        }
        let flight = UsageHistoryStore(url: nil)
        flight.add(t(1, 1), to: ipad, name: "iPad", at: date("2026-11-11T01:00:00+09:00"), in: tokyo)
        flight.add(t(2, 2), to: ipad, name: "iPad", at: date("2026-11-10T17:00:00Z"), in: newYork)
        flight.add(t(4, 4), to: ipad, name: "iPad", at: date("2026-11-11T06:00:00Z"), in: newYork)
        XCTAssertEqual(days(flight, ipad), ["2026-11-10 2/2", "2026-11-11 5/5"])
    }

    /// 400 days with today: the oldest kept and the one before it, which goes from the file too, and a
    /// device with no day left goes with its name.
    func testDaysPast400AreDropped() {
        let store = store()
        let now = date("2026-11-10T12:00:00-05:00")
        store.add(t(1, 1), to: ipad, name: "iPad", at: date("2025-10-07T12:00:00-04:00"), in: newYork)
        store.add(t(2, 2), to: ipad, name: "iPad", at: date("2025-10-06T23:59:00-04:00"), in: newYork)
        store.add(t(3, 3), to: mac, name: "Mac", at: date("2025-10-06T12:00:00-04:00"), in: newYork)
        store.save(at: now, in: newYork)
        XCTAssertEqual(days(store, ipad), ["2025-10-07 1/1"])
        XCTAssertEqual(saved(ipad), ["2025-10-07 1/1"])
        XCTAssertEqual(Set(self.store().history?.devices.keys.map { $0 } ?? []), [ipad])
    }

    /// Days pass 400 with nothing used too, after a relaunch or not, and the file is only written for that.
    func testDaysPast400AreDroppedWithNothingNew() throws {
        let store = store()
        let used = date("2025-10-06T12:00:00-04:00")
        store.add(t(1, 1), to: ipad, name: "iPad", at: used, in: newYork)
        store.save(at: used, in: newYork)
        let relaunched = self.store()
        let later = date("2026-11-10T12:00:00-05:00")
        for store in [store, relaunched] {
            store.saveIfDue(at: later, in: newYork)
            XCTAssertEqual(store.history, UsageHistory())
        }
        XCTAssertEqual(self.store().history, UsageHistory())
        try FileManager.default.removeItem(at: url)
        relaunched.save(at: later, in: newYork)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "nothing more to drop")
    }

    // MARK: The file

    func testItsReadBackAfterARelaunchAndAddedTo() throws {
        let now = date("2026-11-10T12:00:00-05:00")
        let first = store()
        XCTAssertEqual(first.history, UsageHistory(), "no file is no history")
        first.save(at: now, in: newYork)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "nothing to save")
        first.add(t(1, 10), to: ipad, name: "iPad", at: now, in: newYork)
        first.save(at: now, in: newYork)
        first.save(at: now, in: newYork) // nothing new, nothing added twice
        XCTAssertEqual(saved(ipad), ["2026-11-10 1/10"])
        let relaunched = store()
        relaunched.add(t(2, 20), to: ipad, name: "iPad", at: now, in: newYork)
        relaunched.save(at: now, in: newYork)
        XCTAssertEqual(days(relaunched, ipad), ["2026-11-10 3/30"])
        XCTAssertEqual(saved(ipad), ["2026-11-10 3/30"])
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, "it stays on this iPhone")
        XCTAssertEqual(UsageHistoryStore.defaultURL.deletingLastPathComponent().lastPathComponent, "UsageHistory", "in a folder of its own")
        XCTAssertEqual(log, [])
    }

    /// The file is there and can't be read, as before the first unlock after a restart: it isn't taken
    /// for none, what comes in waits, and both are there once it can be read.
    func testAFileThatCantBeReadYetIsLeftAloneAndAddedToLater() throws {
        try XCTSkipIf(getuid() == 0, "root reads anything")
        let now = date("2026-11-10T12:00:00-05:00")
        let before = store()
        before.add(t(1, 10), to: ipad, name: "iPad", at: now, in: newYork)
        before.save(at: now, in: newYork)
        try setPermissions(0o000, url)
        let locked = store()
        XCTAssertNil(locked.history, "not known, which isn't empty")
        locked.add(t(2, 20), to: ipad, name: "iPad", at: now, in: newYork)
        locked.add(t(3, 30), to: mac, name: "Mac", at: now, in: newYork)
        locked.rename([ipad: "Lena's iPad", UUID(): "Used nothing"])
        locked.save(at: now, in: newYork)
        locked.save(at: now, in: newYork)
        XCTAssertNil(locked.history)
        XCTAssertEqual(log.count, 1, "said once: \(log)")
        try setPermissions(0o644, url)
        XCTAssertEqual(saved(ipad), ["2026-11-10 1/10"], "not written over")
        locked.save(at: now, in: newYork)
        XCTAssertEqual(saved(ipad), ["2026-11-10 3/30"])
        XCTAssertEqual(saved(mac), ["2026-11-10 3/30"])
        XCTAssertEqual(store().history?.devices.mapValues(\.name), [ipad: "Lena's iPad", mac: "Mac"])
    }

    /// A file that reads as something else, a newer Tether's say, is kept beside the new one.
    func testADamagedFileIsSetAsideNotWrittenOver() throws {
        try Data("not a history".utf8).write(to: url)
        try Data("an earlier one".utf8).write(to: aside)
        let now = date("2026-11-10T12:00:00-05:00")
        let store = store()
        XCTAssertEqual(store.history, UsageHistory())
        store.add(t(1, 10), to: ipad, name: "iPad", at: now, in: newYork)
        store.save(at: now, in: newYork)
        XCTAssertEqual(saved(ipad), ["2026-11-10 1/10"])
        XCTAssertEqual(try Data(contentsOf: aside), Data("not a history".utf8))
        XCTAssertEqual(log.count, 1, "\(log)")
    }

    /// Set aside or not at all: where it can't be moved, it isn't written over either.
    func testADamagedFileThatCantBeSetAsideStays() throws {
        try XCTSkipIf(getuid() == 0, "root writes anywhere")
        try Data("not a history".utf8).write(to: url)
        try setPermissions(0o500, directory)
        let now = date("2026-11-10T12:00:00-05:00")
        let store = store()
        store.add(t(1, 10), to: ipad, name: "iPad", at: now, in: newYork)
        store.save(at: now, in: newYork)
        XCTAssertNil(store.history)
        try setPermissions(0o755, directory)
        XCTAssertEqual(try Data(contentsOf: url), Data("not a history".utf8))
        store.save(at: now, in: newYork)
        XCTAssertEqual(saved(ipad), ["2026-11-10 1/10"], "kept until it could be saved")
    }

    /// A save that fails keeps what it had for the next one, and nothing counts twice.
    func testAFailedSaveIsTriedAgainWithNothingLostOrDoubled() throws {
        try XCTSkipIf(getuid() == 0, "root writes anywhere")
        let now = date("2026-11-10T12:00:00-05:00")
        let store = store()
        store.add(t(1, 10), to: ipad, name: "iPad", at: now, in: newYork)
        store.save(at: now, in: newYork)
        try setPermissions(0o500, directory)
        store.add(t(2, 20), to: ipad, name: "iPad", at: now, in: newYork)
        store.saveIfDue(at: now.addingTimeInterval(60), in: newYork)
        store.saveIfDue(at: now.addingTimeInterval(120), in: newYork)
        XCTAssertEqual(days(store, ipad), ["2026-11-10 3/30"], "still shown")
        XCTAssertEqual(log.count, 1, "said once: \(log)")
        try setPermissions(0o755, directory)
        XCTAssertEqual(saved(ipad), ["2026-11-10 1/10"])
        store.saveIfDue(at: now.addingTimeInterval(121), in: newYork)
        XCTAssertEqual(saved(ipad), ["2026-11-10 1/10"], "a minute after the last try")
        store.saveIfDue(at: now.addingTimeInterval(180), in: newYork)
        XCTAssertEqual(saved(ipad), ["2026-11-10 3/30"])
    }

    /// At most once a minute, and a clock set back doesn't stop it.
    func testWritesAreAMinuteApart() {
        let now = date("2026-11-10T12:00:00-05:00")
        let store = store()
        store.add(t(1, 1), to: ipad, name: "iPad", at: now, in: newYork)
        store.saveIfDue(at: now, in: newYork)
        store.add(t(1, 1), to: ipad, name: "iPad", at: now, in: newYork)
        store.saveIfDue(at: now.addingTimeInterval(59), in: newYork)
        XCTAssertEqual(saved(ipad), ["2026-11-10 1/1"])
        store.saveIfDue(at: now.addingTimeInterval(-3600), in: newYork)
        XCTAssertEqual(saved(ipad), ["2026-11-10 2/2"])
    }

    func testANewNameIsSavedForEveryDayAndOnlyForADeviceWithDays() {
        let now = date("2026-11-10T12:00:00-05:00")
        let store = store()
        store.add(t(1, 1), to: ipad, name: "Device", at: now, in: newYork)
        store.save(at: now, in: newYork)
        store.rename([ipad: "iPad", mac: "Mac"])
        XCTAssertEqual(store.history?.rows.map(\.name), ["iPad"])
        store.save(at: now, in: newYork)
        XCTAssertEqual(self.store().history?.devices.mapValues(\.name), [ipad: "iPad"])
    }

    // MARK: In the session

    private var server: FakeServer!
    private var secrets = FlakySecrets()
    private var session: HotspotSession!
    private var address: String? = Hotspot.host
    private var sceneActive = true
    private var now = Date()
    private var resetDay = ResetDay.default
    private var calendar = Calendar(identifier: .gregorian)
    private let usageDefaults = UserDefaults(suiteName: "UsageHistoryTests")!

    /// A launch over what the Keychain, the defaults and the file hold: a new server, whose counters
    /// start from zero.
    private func launch() {
        calendar.timeZone = newYork
        server = FakeServer()
        session = HotspotSession(devices: WireGuardDevices(secrets: secrets), server: server, keepAlive: FakeSound(), page: FakePage(),
                                 sceneActive: sceneActive, hotspotAddress: { [unowned self] in address }, usageDefaults: usageDefaults,
                                 usageHistory: store(), calendar: calendar, now: { [unowned self] in now }, resetDay: { [unowned self] in resetDay })
        session.syncWithHotspot()
    }

    /// Sharing at noon on November 10, with these devices listed, at 10.7.0.2 and up.
    private func sharing(_ names: String...) throws -> [WireGuardSetup.Peer] {
        var setup = WireGuardSetup.new()
        let peers = try names.map { try XCTUnwrap(setup.addPeer(name: $0)) }
        secrets.data = try JSONEncoder().encode(setup)
        now = date("2026-11-10T12:00:00-05:00")
        launch()
        return peers
    }

    /// The device's counter is at these bytes, read now.
    private func read(_ address: String, _ up: UInt64, _ down: UInt64) {
        server.peerTraffic[address] = t(up, down)
        session.sampleTraffic()
    }

    private func recorded(_ id: UUID) -> [String]? { days(session.usageHistory, id) }

    /// The names the history has, sorted.
    private func names() -> [String]? { session.usageHistory.history?.devices.values.map(\.name).sorted() }

    /// The same read twice adds nothing, midnight starts a day, and a server started again goes on.
    func testTheSessionFilesEachReadUnderItsDay() throws {
        let ipad = try sharing("iPad")[0]
        read(ipad.address, 1, 10)
        read(ipad.address, 1, 10)
        now = date("2026-11-10T23:59:59-05:00")
        read(ipad.address, 2, 20)
        now = date("2026-11-11T00:00:00-05:00")
        read(ipad.address, 5, 50)
        address = nil
        session.syncWithHotspot()
        address = Hotspot.host
        session.syncWithHotspot()
        read(ipad.address, 6, 60)
        XCTAssertEqual(recorded(ipad.id), ["2026-11-10 2/20", "2026-11-11 4/40"])
    }

    /// Launched again, the counters start from zero, whether below or above the last read.
    func testARelaunchAndCountersThatStartOverCountInFull() throws {
        let ipad = try sharing("iPad")[0]
        read(ipad.address, 10, 100)
        read(ipad.address, 2, 20)
        session.saveUsage()
        launch()
        read(ipad.address, 30, 300)
        XCTAssertEqual(recorded(ipad.id), ["2026-11-10 42/420"])
    }

    /// Whatever calendar the iPhone is set to: 2026 is 2569 in the Buddhist one.
    func testTheDaysAreGregorianOnAnyCalendar() throws {
        for identifier in [Calendar.Identifier.buddhist, .islamicUmmAlQura, .japanese] {
            calendar = Calendar(identifier: identifier)
            let ipad = try sharing("iPad")[0]
            read(ipad.address, 1, 10)
            XCTAssertEqual(recorded(ipad.id), ["2026-11-10 1/10"], "\(identifier)")
        }
    }

    /// The month starting over, by its day or by a new reset day, changes no day.
    func testTheResetDayDoesntTouchTheDays() throws {
        let ipad = try sharing("iPad")[0]
        read(ipad.address, 1, 10)
        resetDay = ResetDay(15)!
        session.resetDayChanged()
        read(ipad.address, 2, 20)
        now = date("2026-12-15T12:00:00-05:00")
        read(ipad.address, 3, 30)
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, t(1, 10), "a new month")
        XCTAssertEqual(recorded(ipad.id), ["2026-11-10 2/20", "2026-12-15 1/10"])
    }

    /// The proxy's data is its own, under the name its screen has, and stays while it's off.
    func testTheProxyHasItsOwnRow() throws {
        let ipad = try sharing("iPad")[0]
        XCTAssertTrue(session.setProxy(on: true))
        let proxy = try XCTUnwrap(session.proxy)
        server.proxyTraffic = t(7, 70)
        read(ipad.address, 1, 10)
        XCTAssertTrue(session.setProxy(on: false))
        session.sampleTraffic()
        XCTAssertEqual(recorded(proxy.id), ["2026-11-10 7/70"])
        XCTAssertEqual(recorded(ipad.id), ["2026-11-10 1/10"])
        XCTAssertEqual(names(), ["Proxy", "iPad"])
    }

    /// Renamed, then removed, a device keeps its days under its last name while its month is cleared,
    /// and the next device at its address starts its own.
    func testARemovedDeviceKeepsItsDaysAndItsAddressStartsAfresh() throws {
        let ipad = try sharing("iPad")[0]
        read(ipad.address, 1, 10)
        session.renameWireGuardDevice(ipad.id, to: "Lena's iPad")
        XCTAssertTrue(session.removeWireGuardDevice(ipad.id))
        server.peerTraffic = [:] // the server drops what it counted there, see CarriedDevices
        session.sampleTraffic()
        XCTAssertEqual(session.usage(of: ipad.id), MonthlyUsage.Usage())
        session.openAddWindow()
        let next = try XCTUnwrap(session.wireGuardReady)
        XCTAssertEqual(next.address, ipad.address)
        server.connected = [next.address]
        read(next.address, 3, 30)
        session.saveUsage()
        launch()
        XCTAssertEqual(recorded(ipad.id), ["2026-11-10 1/10"])
        XCTAssertEqual(recorded(next.id), ["2026-11-10 3/30"])
        XCTAssertEqual(names(), ["Device", "Lena's iPad"])
    }

    /// A new config is the same device: its days go on, with the new address counted in full.
    func testANewConfigGoesOnWithTheDevicesDays() throws {
        let ipad = try sharing("iPad")[0]
        read(ipad.address, 1, 10)
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        server.peerTraffic = [ready.address: t(3, 30)]
        session.sampleTraffic()
        XCTAssertEqual(recorded(ipad.id), ["2026-11-10 4/40"])
        XCTAssertEqual(names(), ["iPad"])
    }

    /// A device whose claim can't be saved uses data as the ready one, with no name: it's counted once
    /// it's listed, all of it, and only once.
    func testAReadyDeviceIsCountedOnceItsListed() throws {
        _ = try sharing()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        secrets.savesFail = true
        server.connected = [ready.address]
        read(ready.address, 1, 10)
        read(ready.address, 2, 20)
        XCTAssertEqual(session.usageHistory.history?.rows, [])
        secrets.savesFail = false
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.map(\.id), [ready.id])
        XCTAssertEqual(recorded(ready.id), ["2026-11-10 2/20"])
        XCTAssertEqual(names(), ["Device"])
    }

    /// The same with a new config: the listed device's first read there counts all of it.
    func testANewConfigThatCouldntBeSavedAtFirstCountsOnce() throws {
        let ipad = try sharing("iPad")[0]
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        secrets.savesFail = true
        server.connected = [ready.address]
        read(ready.address, 1, 10)
        secrets.savesFail = false
        read(ready.address, 2, 20)
        XCTAssertEqual(session.usageHistory.history?.rows.map(\.used), [t(2, 20)])
        XCTAssertEqual(recorded(ipad.id), ["2026-11-10 2/20"])
    }

    /// A restore clears a device's month and none of its days: one it removes keeps them, and one it
    /// brings back, by the id in the backup, goes on with them.
    func testARestoreKeepsEveryDevicesDays() throws {
        let peers = try sharing("iPad", "Pixel")
        let ipad = peers[0], pixel = peers[1]
        read(ipad.address, 1, 10)
        let backup = try XCTUnwrap(session.backupSetup)
        XCTAssertTrue(session.removeWireGuardDevice(ipad.id))
        server.peerTraffic = [pixel.address: t(2, 20)] // since the last read: the restore counts it
        XCTAssertTrue(session.restoreWireGuard(backup))
        XCTAssertEqual(session.usage(of: ipad.id).thisMonth, t(0, 0))
        server.peerTraffic = [ipad.address: t(4, 40)]
        session.sampleTraffic()
        XCTAssertEqual(recorded(ipad.id), ["2026-11-10 5/50"])
        XCTAssertEqual(recorded(pixel.id), ["2026-11-10 2/20"])
        var other = WireGuardSetup.new()
        _ = other.addPeer(name: "MacBook")
        XCTAssertTrue(session.restoreWireGuard(other))
        XCTAssertEqual(recorded(ipad.id), ["2026-11-10 5/50"])
        XCTAssertEqual(names(), ["Pixel", "iPad"])
    }

    /// A screen drawn while the file can't be read is drawn again once it can, also with the hotspot off
    /// and nothing else new.
    func testAHistoryThatCanBeReadAgainIsAnnouncedOnce() throws {
        try XCTSkipIf(getuid() == 0, "root reads anything")
        let ipad = try sharing("iPad")[0]
        read(ipad.address, 1, 10)
        session.saveUsage()
        try setPermissions(0o000, url)
        address = nil
        launch()
        session.watch()
        XCTAssertNil(session.usageDays(of: ipad.id))
        var changes = 0
        session.willChange = { changes += 1 }
        now += 60
        session.watch()
        XCTAssertEqual(changes, 0, "still can't be read")
        try setPermissions(0o644, url)
        now += 60
        session.watch()
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(session.usageDays(of: ipad.id)?.days.last?.used, t(1, 10))
        now += 60
        session.watch()
        XCTAssertEqual(changes, 1, "once")
    }

    /// While the Keychain is locked the setup lists no devices, which drops no days and no names.
    func testALockedStartKeepsTheDays() throws {
        try XCTSkipIf(getuid() == 0, "root reads anything")
        let ipad = try sharing("iPad")[0]
        read(ipad.address, 1, 10)
        session.saveUsage()
        secrets.failing = true
        try setPermissions(0o000, url)
        launch()
        session.watch()
        session.saveUsage()
        secrets.failing = false
        session.watch() // the Keychain first, the file still can't be read
        read(ipad.address, 2, 20)
        XCTAssertNil(recorded(ipad.id))
        try setPermissions(0o644, url)
        now = now.addingTimeInterval(60)
        session.watch()
        XCTAssertEqual(saved(ipad.id), ["2026-11-10 3/30"])
        XCTAssertEqual(names(), ["iPad"])
    }

    /// Saved by the watcher at most once a minute, and at once when sharing stops and when Tether
    /// leaves the screen, which `Model` says with `saveUsage`.
    func testItsSavedEachMinuteAndWhenSharingStops() throws {
        let ipad = try sharing("iPad")[0]
        read(ipad.address, 1, 10)
        session.watch()
        XCTAssertEqual(saved(ipad.id), ["2026-11-10 1/10"])
        read(ipad.address, 2, 20)
        session.watch()
        XCTAssertEqual(saved(ipad.id), ["2026-11-10 1/10"], "not within the minute")
        session.saveUsage()
        XCTAssertEqual(saved(ipad.id), ["2026-11-10 2/20"])
        server.peerTraffic[ipad.address] = t(3, 30) // after the last read
        address = nil
        session.syncWithHotspot()
        XCTAssertEqual(saved(ipad.id), ["2026-11-10 3/30"])
    }
}

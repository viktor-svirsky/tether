import XCTest
@testable import TetherCore

/// A guest's device (#525): kept for a set time, then gone for good. A guest staying longer than
/// picked, or coming back, is what matters most here, and then removing a device that isn't one.
@MainActor
final class GuestTests: XCTestCase {
    private let hotspot = "172.20.10.1"
    private var server: FakeServer!
    private var secrets: FlakySecrets!
    private var devices: WireGuardDevices!
    private var page: FakePage!
    private var session: HotspotSession!
    private var address: String?
    private var now = Date()
    private var log: [String] = []
    /// What VoiceOver was told.
    private var said: [String] = []
    private var vpn: String?
    private var onlyThroughVPN = false
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private let usageDefaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "GuestTests.usage")!
        defaults.removePersistentDomain(forName: "GuestTests.usage")
        return defaults
    }()
    private let settingsDefaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "GuestTests.settings")!
        defaults.removePersistentDomain(forName: "GuestTests.settings")
        return defaults
    }()

    override func setUp() async throws {
        try await super.setUp()
        usageDefaults.removePersistentDomain(forName: "GuestTests.usage")
        settingsDefaults.removePersistentDomain(forName: "GuestTests.settings")
        now = at(18, 0)
        address = hotspot
        log = []
        said = []
        vpn = nil
        onlyThroughVPN = false
    }

    /// October 2026, UTC.
    private func at(_ hour: Int, _ minute: Int, _ second: Int = 0, day: Int = 17) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute, second: second))!
    }

    private func makeSession(saved: WireGuardSetup? = nil, raw: Data? = nil) {
        secrets = FlakySecrets()
        secrets.data = raw ?? saved.flatMap { try? JSONEncoder().encode($0) }
        launch()
    }

    /// A launch over what the Keychain and the defaults hold now.
    private func launch() {
        server = FakeServer()
        page = FakePage()
        devices = WireGuardDevices(secrets: secrets)
        session = HotspotSession(devices: devices, server: server, keepAlive: FakeSound(), page: page, sceneActive: true,
                                 hotspotAddress: { [unowned self] in address },
                                 usageDefaults: usageDefaults, settingsDefaults: settingsDefaults, calendar: calendar,
                                 now: { [unowned self] in now },
                                 internetVPN: { [unowned self] in Interfaces.Reading(vpn: vpn) },
                                 onlyThroughVPN: { [unowned self] in onlyThroughVPN },
                                 log: { [unowned self] in log.append($0) })
        session.announce = { [unowned self] in said.append($0.replacingOccurrences(of: "\u{202F}", with: " ")) }
    }

    /// The iPad and the Windows PC, sharing.
    @discardableResult
    private func sharing() throws -> (ipad: WireGuardSetup.Peer, pc: WireGuardSetup.Peer) {
        var setup = WireGuardSetup.new()
        let ipad = try XCTUnwrap(setup.addPeer(name: "iPad"))
        let pc = try XCTUnwrap(setup.addPeer(name: "Windows PC"))
        makeSession(saved: setup)
        session.syncWithHotspot()
        XCTAssertTrue(server.running)
        return (ipad, pc)
    }

    private var listed: [String] { session.wireGuardPeers.map(\.name) }
    /// Every key the server was last given, the ready one's included.
    private var letIn: [Data] { server.lastSetup?.serverPeers.map(\.publicKey) ?? [] }

    private func stored() throws -> WireGuardSetup {
        try JSONDecoder().decode(WireGuardSetup.self, from: try XCTUnwrap(secrets.data))
    }

    private func peer(_ id: WireGuardSetup.Peer.ID) -> WireGuardSetup.Peer? { session.wireGuardPeers.first { $0.id == id } }

    private func keep(_ peer: WireGuardSetup.Peer, _ length: WireGuardSetup.KeepLength = .hour,
                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(session.keepWireGuardDevice(peer.id, for: length), file: file, line: line)
    }

    private func download(_ nonce: String? = nil) -> ConfigPage.Response { page.ask(.config(nonce: nonce)) }

    // MARK: How long

    func testTheLengthsEnd() {
        XCTAssertNil(WireGuardSetup.KeepLength.always.expires(from: now, calendar: calendar))
        XCTAssertEqual(WireGuardSetup.KeepLength.hour.expires(from: now, calendar: calendar), at(19, 0))
        XCTAssertEqual(WireGuardSetup.KeepLength.untilTomorrow.expires(from: now, calendar: calendar), at(6, 0, day: 18))
        XCTAssertEqual(WireGuardSetup.KeepLength.untilTomorrow.expires(from: at(5, 0), calendar: calendar), at(6, 0, day: 18),
                       "before 6:00 it's still tomorrow's, as a pause's")
        var warsaw = Calendar(identifier: .gregorian)
        warsaw.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        // The night the clocks go back.
        let evening = warsaw.date(from: DateComponents(year: 2026, month: 10, day: 24, hour: 23))!
        let end = WireGuardSetup.KeepLength.untilTomorrow.expires(from: evening, calendar: warsaw)
        XCTAssertEqual(end, warsaw.date(from: DateComponents(year: 2026, month: 10, day: 25, hour: 6)))
    }

    func testInTheMenuUntilTomorrowSaysWhen() {
        func title(_ length: WireGuardSetup.KeepLength, _ time: Date) -> String {
            length.menuTitle(from: time, calendar: calendar).replacingOccurrences(of: "\u{202F}", with: " ")
        }
        let six = Format.time(at(6, 0), calendar: calendar, locale: .current).replacingOccurrences(of: "\u{202F}", with: " ")
        XCTAssertEqual(title(.untilTomorrow, now), "Until tomorrow, \(six)")
        XCTAssertEqual(title(.untilTomorrow, at(1, 0)), "Until tomorrow, \(six)", "after midnight too")
        XCTAssertEqual(title(.always, now), "Always")
        XCTAssertEqual(title(.hour, now), "For 1 hour")
    }

    /// Under Keep this device: what the time does, or for one that stays, that picking one makes it a guest's.
    func testTheHelpFollowsWhatIsSaved() {
        XCTAssertEqual(Copy.guestHelp(expires: nil), "Choose a time to make this a guest device.")
        XCTAssertEqual(Copy.guestHelp(expires: now),
                       "After that time this config stops working and the device is removed. The proxy, if on, still lets anyone on the hotspot in.")
    }

    // MARK: When it goes

    func testAGuestGoesAtItsTimeNotASecondBefore() throws {
        let (ipad, pc) = try sharing()
        keep(ipad)
        now = at(18, 59, 59)
        session.watch()
        XCTAssertEqual(listed, ["iPad", "Windows PC"])
        XCTAssertTrue(letIn.contains(ipad.publicKey))
        now = at(19, 0)
        session.watch()
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertFalse(letIn.contains(ipad.publicKey))
        XCTAssertTrue(letIn.contains(pc.publicKey))
        XCTAssertEqual(try stored().peers.map(\.name), ["Windows PC"], "gone for good")
        XCTAssertEqual(try stored().expiredGuests?.map(\.publicKey), [ipad.publicKey])
        XCTAssertTrue(session.timeUp.contains(ipad.id))
        now = at(12, 0, day: 30)
        launch()
        session.syncWithHotspot()
        session.watch()
        XCTAssertEqual(listed, ["Windows PC"], "a device that isn't a guest stays")
        XCTAssertFalse(letIn.contains(ipad.publicKey))
    }

    func testTheSamplerAlsoEndsIt() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        server.connected = [ipad.address]
        session.sampleTraffic()
        XCTAssertTrue(session.wireGuardConnected.contains(ipad.address))
        now = at(19, 0)
        session.sampleTraffic()
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertFalse(letIn.contains(ipad.publicKey))
        XCTAssertFalse(session.connectedPeers.contains { $0.id == ipad.id })
    }

    func testARemovalThatCantBeSavedKeepsItOutAndIsTriedAgain() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        server.connected = [ipad.address]
        session.sampleTraffic()
        secrets.savesFail = true
        now = at(19, 0)
        session.watch()
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertFalse(letIn.contains(ipad.publicKey))
        XCTAssertFalse(session.connectedPeers.contains { $0.id == ipad.id })
        XCTAssertFalse(session.wireGuardConnected.contains(ipad.address))
        XCTAssertEqual(session.shortcutDevices()?.map(\.name), ["Windows PC"])
        XCTAssertEqual(try stored().peers.map(\.name), ["iPad", "Windows PC"], "not saved")

        now = at(18, 0) // the clock set back
        session.watch()
        session.sampleTraffic()
        XCTAssertEqual(listed, ["Windows PC"], "once its time was up it stays up")
        XCTAssertFalse(letIn.contains(ipad.publicKey))
        XCTAssertFalse(session.keepWireGuardDevice(ipad.id, for: .always))

        secrets.savesFail = false
        session.watch()
        XCTAssertEqual(try stored().peers.map(\.name), ["Windows PC"])
        XCTAssertEqual(try stored().expiredGuests?.map(\.publicKey), [ipad.publicKey])
    }

    func testItGoesWithTheHotspotOff() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        address = nil
        session.syncWithHotspot()
        XCTAssertFalse(server.running)
        now = at(19, 0)
        session.watch()
        XCTAssertEqual(try stored().peers.map(\.name), ["Windows PC"])
        XCTAssertEqual(listed, ["Windows PC"])
    }

    /// Tether was closed past its time: gone before the server starts.
    func testItIsNeverLetInAtAStartAfterItsTime() throws {
        for savesFail in [false, true] {
            var setup = WireGuardSetup.new()
            let ipad = try XCTUnwrap(setup.addPeer(name: "iPad"))
            _ = try XCTUnwrap(setup.addPeer(name: "Windows PC"))
            setup.peers[0].expires = at(17, 0)
            makeSession(saved: setup)
            secrets.savesFail = savesFail
            session.syncWithHotspot()
            session.watch()
            XCTAssertTrue(server.running)
            XCTAssertFalse(server.setups.contains { $0.serverPeers.contains { $0.publicKey == ipad.publicKey } })
            XCTAssertEqual(listed, ["Windows PC"])
        }
    }

    func testChangedToAlwaysBeforeItsEndItStays() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        now = at(18, 59)
        keep(ipad, .always)
        XCTAssertNil(peer(ipad.id)?.expires)
        now = at(12, 0, day: 20)
        session.watch()
        XCTAssertEqual(listed, ["iPad", "Windows PC"])
        XCTAssertTrue(letIn.contains(ipad.publicKey))
    }

    func testExtendedItStaysPastTheFirstEnd() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        now = at(18, 30)
        keep(ipad, .untilTomorrow)
        now = at(19, 0)
        session.watch()
        XCTAssertEqual(listed, ["iPad", "Windows PC"])
        now = at(6, 0, day: 18)
        session.watch()
        XCTAssertEqual(listed, ["Windows PC"])
    }

    func testAfterItsTimeItCantBeKeptAgain() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        now = at(19, 0)
        XCTAssertFalse(session.keepWireGuardDevice(ipad.id, for: .always), "at its time")
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertFalse(session.keepWireGuardDevice(UUID(), for: .hour), "not there")
    }

    func testAGoneGuestCantBePausedRenamedOrLimitedBackIn() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        secrets.savesFail = true
        now = at(19, 0)
        session.watch()
        secrets.savesFail = false
        XCTAssertEqual(session.shortcutPause(ipad.id, named: "iPad", for: .hour), ShortcutReply.gone("iPad"))
        XCTAssertEqual(session.shortcutResume(ipad.id, named: "iPad"), ShortcutReply.gone("iPad"))
        XCTAssertEqual(listed, ["Windows PC"])
    }

    // MARK: Saving the choice

    func testAGuestTimeThatCantBeSavedKeepsWhatWasSavedAndSaysSo() throws {
        let (ipad, _) = try sharing()
        secrets.savesFail = true
        XCTAssertFalse(session.keepWireGuardDevice(ipad.id, for: .hour))
        XCTAssertNil(peer(ipad.id)?.expires)
        XCTAssertEqual(session.guestProblem?.device, ipad.id)
        let stays = session.guestProblem?.text
        secrets.savesFail = false
        session.renameWireGuardDevice(ipad.id, to: "Anna's iPad")
        XCTAssertEqual(session.guestProblem?.text, stays, "a rename doesn't clear it")
        keep(ipad)
        XCTAssertNil(session.guestProblem)

        secrets.savesFail = true
        XCTAssertFalse(session.keepWireGuardDevice(ipad.id, for: .always))
        XCTAssertEqual(peer(ipad.id)?.expires, at(19, 0), "it still goes then")
        XCTAssertNotNil(session.guestProblem)
        XCTAssertNotEqual(session.guestProblem?.text, stays, "it doesn't stay until removed")
        secrets.savesFail = false
        launch()
        XCTAssertEqual(peer(ipad.id)?.expires, at(19, 0))
    }

    // MARK: Add a device

    /// A device scans the code in Add a device and connects.
    private func addWithTheSheet() throws -> WireGuardSetup.Peer {
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        session.sampleTraffic()
        return try XCTUnwrap(peer(ready.id))
    }

    /// The guest can't take a second config that stays.
    func testPickingAGuestTimeEndsAddADevicesCode() throws {
        try sharing()
        let guest = try addWithTheSheet()
        let next = try XCTUnwrap(session.wireGuardReady)
        XCTAssertTrue(letIn.contains(next.publicKey))
        keep(guest)
        XCTAssertFalse(session.addWindowOpen)
        XCTAssertNotEqual(session.wireGuardReady?.publicKey, next.publicKey)
        XCTAssertNil(server.lastSetup?.ready)
        XCTAssertNotEqual(download().status, .ok)
        XCTAssertEqual(session.wireGuardPeers.count, 3)
        session.closeAddWindow()
        XCTAssertFalse(session.addWindowOpen, "closing the sheet doesn't open it for 10 more minutes")
        now = now.addingTimeInterval(60)
        session.watch()
        XCTAssertNil(server.lastSetup?.ready)
        // The sheet opened again has a code, as always.
        session.openAddWindow()
        XCTAssertNotNil(server.lastSetup?.ready)
    }

    /// Chosen on its screen while the code of a sheet just closed still works.
    func testPickingAGuestTimeAfterTheSheetClosedEndsItsCodeToo() throws {
        try sharing()
        let guest = try addWithTheSheet()
        session.closeAddWindow()
        XCTAssertTrue(session.addWindowOpen)
        keep(guest)
        XCTAssertFalse(session.addWindowOpen)
        XCTAssertNotEqual(download().status, .ok)
    }

    func testPickingAlwaysLeavesTheCodeWorking() throws {
        try sharing()
        let device = try addWithTheSheet()
        keep(device, .always)
        XCTAssertTrue(session.addWindowOpen)
        XCTAssertNotNil(server.lastSetup?.ready)
    }

    // MARK: A new config

    func testANewConfigKeepsTheGuestTime() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        session.sampleTraffic()
        XCTAssertEqual(peer(ipad.id)?.publicKey, ready.publicKey)
        XCTAssertEqual(peer(ipad.id)?.expires, at(19, 0))
        now = at(19, 0)
        session.watch()
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertEqual(try stored().expiredGuests?.map(\.publicKey), [ready.publicKey])
    }

    func testItsTimeUpWhileItsNewConfigIsOpenEndsBothKeys() throws {
        for savesFail in [false, true] {
            let (ipad, pc) = try sharing()
            now = at(18, 0)
            keep(ipad)
            session.openAddWindow(replacing: ipad.id)
            let ready = try XCTUnwrap(session.wireGuardReady)
            XCTAssertTrue(letIn.contains(ready.publicKey))
            secrets.savesFail = savesFail
            now = at(19, 0)
            // A download before any round has seen it.
            XCTAssertNotEqual(download().status, .ok, "\(savesFail)")
            XCTAssertNil(session.replacing)
            XCTAssertFalse(session.addWindowOpen)
            XCTAssertFalse(letIn.contains(ipad.publicKey), "\(savesFail)")
            XCTAssertFalse(letIn.contains(ready.publicKey), "\(savesFail)")
            XCTAssertNotEqual(session.wireGuardReady?.publicKey, ready.publicKey)
            XCTAssertEqual(listed, ["Windows PC"])
            session.closeAddWindow()
            XCTAssertFalse(session.addWindowOpen)
            now = at(19, 1)
            session.watch()
            XCTAssertNotEqual(download().status, .ok)
            XCTAssertEqual(session.wireGuardPeers.map(\.publicKey), [pc.publicKey])
        }
    }

    func testAHandshakeAtItsTimeClaimsNothing() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        now = at(19, 0)
        session.sampleTraffic()
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertFalse(letIn.contains(ready.publicKey))
    }

    /// The page repeats a download to a browser that asks again: not once the guest's time is up.
    func testADownloadedNewConfigIsntHandedOutAfterItsTime() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        session.openAddWindow(replacing: ipad.id)
        XCTAssertEqual(download().status, .ok)
        XCTAssertEqual(peer(ipad.id)?.expires, at(19, 0))
        now = at(19, 0)
        XCTAssertNotEqual(download().status, .ok)
        XCTAssertEqual(listed, ["Windows PC"])
        session.closeAddWindow()
        XCTAssertNotEqual(download().status, .ok)
        XCTAssertEqual(listed, ["Windows PC"])
    }

    /// The claim ends the code: left open, the guest's next download would be a device that stays.
    func testAGuestsDownloadedNewConfigEndsTheCode() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        session.openAddWindow(replacing: ipad.id)
        let first = download("a")
        XCTAssertEqual(first.status, .ok)
        XCTAssertFalse(session.addWindowOpen)
        XCTAssertNil(session.replacing)
        XCTAssertNil(server.lastSetup?.ready)
        XCTAssertEqual(download("a"), first, "a browser that fetches twice still gets it")
        XCTAssertNotEqual(download("b").status, .ok)
        XCTAssertNotEqual(download().status, .ok)
        session.closeAddWindow()
        XCTAssertFalse(session.addWindowOpen)
        now = at(18, 1)
        session.watch()
        XCTAssertNotEqual(download("b").status, .ok)
        XCTAssertNil(server.lastSetup?.ready)
        XCTAssertEqual(session.wireGuardPeers.count, 2)
    }

    func testAGuestsNewConfigIsntRepeatedAfterItsTime() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        now = at(18, 59, 58)
        session.openAddWindow(replacing: ipad.id)
        XCTAssertEqual(download("a").status, .ok)
        now = at(19, 0, 1)
        XCTAssertNotEqual(download("a").status, .ok)
        XCTAssertEqual(listed, ["Windows PC"])
    }

    /// Scanned: the code ends too, and the sheet still follows the device to Connected.
    func testAGuestsScannedNewConfigEndsTheCode() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        let before = try XCTUnwrap(peer(ipad.id))
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        session.sampleTraffic()
        XCTAssertFalse(session.addWindowOpen)
        XCTAssertNil(server.lastSetup?.ready)
        XCTAssertNotEqual(session.wireGuardReady?.publicKey, ready.publicKey)
        XCTAssertNotEqual(download().status, .ok)
        session.sampleTraffic()
        let follow = AddDeviceFollow(follows: nil, ready: ready.id, replacing: before)
        XCTAssertTrue(follow.progress(peers: session.wireGuardPeers, connected: session.wireGuardConnected, hotspotOn: true).finished)
    }

    /// A restore lists a scanned device first, and may then restore nothing.
    func testAGuestsNewConfigClaimedByARestoreEndsTheCode() throws {
        let (ipad, _) = try sharing()
        let old = try read(backup())
        keep(ipad)
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        XCTAssertNotEqual(session.restore(old, cutOff: [.init(name: "x", reason: .notInBackup)]), .restored)
        XCTAssertEqual(peer(ipad.id)?.publicKey, ready.publicKey)
        XCTAssertFalse(session.addWindowOpen)
        XCTAssertNil(server.lastSetup?.ready)
    }

    /// Closed before anything claimed it, the guest's page must not get a device that stays.
    func testClosingAGuestsNewConfigEndsTheCode() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        session.closeAddWindow()
        XCTAssertFalse(session.addWindowOpen)
        XCTAssertNil(server.lastSetup?.ready)
        XCTAssertNotEqual(session.wireGuardReady?.publicKey, ready.publicKey)
        XCTAssertNotEqual(download().status, .ok)
        XCTAssertEqual(session.wireGuardPeers.count, 2)
    }

    func testMadeAGuestWhileItsNewConfigIsOpenEndsTheCode() throws {
        let (ipad, _) = try sharing()
        session.openAddWindow(replacing: ipad.id)
        keep(ipad)
        XCTAssertFalse(session.addWindowOpen)
        XCTAssertNil(session.replacing)
        XCTAssertNil(server.lastSetup?.ready)
        XCTAssertNotEqual(download().status, .ok)
        XCTAssertEqual(session.wireGuardPeers.count, 2)
    }

    func testAnExpiredDeviceCantBeGivenANewConfig() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        now = at(19, 0)
        session.openAddWindow(replacing: ipad.id)
        XCTAssertNil(session.replacing)
        XCTAssertEqual(listed, ["Windows PC"])
    }

    // MARK: What's counted and told

    func testItsLastBytesStayInTheTotalAndItsDays() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        session.sampleTraffic()
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 1_000, bytesDown: 4_000)]
        server.totals = TrafficTotals(bytesUp: 1_000, bytesDown: 4_000)
        now = at(19, 0)
        session.watch() // on screen, so nothing read this before the removal
        XCTAssertEqual(session.totalUsage.thisMonth.total, 5_000)
        XCTAssertEqual(session.usageDays(of: ipad.id)?.days.last?.used.total, 5_000)
    }

    /// What its new config carried before a read listed it is the guest's too, as if it had been listed.
    func testWhatItsUnclaimedNewConfigCarriedGoesToItsDays() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 4_000), ready.address: TrafficTotals(bytesUp: 0, bytesDown: 500)]
        server.totals = TrafficTotals(bytesUp: 0, bytesDown: 4_500)
        server.connected = [ready.address]
        now = at(19, 0)
        session.sampleTraffic()
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertEqual(session.usageDays(of: ipad.id)?.days.last?.used.total, 4_500)
        XCTAssertEqual(session.totalUsage.thisMonth.total, 4_500)
    }

    /// Any change to the server takes the counters of the guest it leaves out, so they're read first.
    func testItsLastBytesAreReadBeforeTheServerIsToldToDropIt() throws {
        let changes: [(String, () -> Void)] = [
            ("the VPN going", { [unowned self] in
                vpn = nil
                session.checkVPN()
            }),
            ("only through a VPN turned on", { [unowned self] in
                onlyThroughVPN = true
                session.checkVPN()
            }),
            ("the DNS choice", { [unowned self] in session.dnsChanged() }),
        ]
        for (name, change) in changes {
            usageDefaults.removePersistentDomain(forName: "GuestTests.usage")
            now = at(18, 0)
            vpn = "utun4"
            onlyThroughVPN = name == "the VPN going"
            let (ipad, _) = try sharing()
            keep(ipad)
            session.sampleTraffic()
            server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 1_000, bytesDown: 4_000)]
            server.totals = TrafficTotals(bytesUp: 1_000, bytesDown: 4_000)
            now = at(19, 0)
            change()
            XCTAssertNil(server.peerTraffic[ipad.address], "\(name): the server dropped it")
            session.watch()
            XCTAssertEqual(session.usageDays(of: ipad.id)?.days.last?.used.total, 5_000, name)
        }
    }

    /// The time passes while a read is handled: what the removal reads is newer than that read, which
    /// must not count again after it.
    func testATimePassingDuringAReadCountsNothingTwice() throws {
        let (ipad, pc) = try sharing()
        keep(ipad)
        func used(_ bytes: UInt64) {
            server.peerTraffic = [pc.address: TrafficTotals(bytesUp: 0, bytesDown: bytes)]
            server.totals = TrafficTotals(bytesUp: 0, bytesDown: bytes)
        }
        used(1_000)
        session.sampleTraffic()
        now = at(18, 59, 59)
        used(2_000)
        server.afterSnapshot = { [unowned self] in
            now = at(19, 0)
            used(3_000)
        }
        session.sampleTraffic()
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertEqual(session.usage(of: pc.id).thisMonth.total, 3_000)
        XCTAssertEqual(session.totalUsage.thisMonth.total, 3_000)
        used(3_500)
        session.sampleTraffic()
        XCTAssertEqual(session.usage(of: pc.id).thisMonth.total, 3_500)
        XCTAssertEqual(session.totalUsage.thisMonth.total, 3_500)
    }

    /// The same read lists a device's new config: what its new key carried counts as that device's.
    func testATimePassingAsANewConfigConnectsCountsBothItsKeys() throws {
        let (ipad, pc) = try sharing()
        keep(ipad)
        server.peerTraffic = [pc.address: TrafficTotals(bytesUp: 0, bytesDown: 1_000)]
        session.sampleTraffic()
        session.openAddWindow(replacing: pc.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        now = at(18, 59, 59)
        server.connected = [ready.address]
        server.peerTraffic[ready.address] = TrafficTotals(bytesUp: 0, bytesDown: 400)
        server.afterSnapshot = { [unowned self] in
            now = at(19, 0)
            server.peerTraffic[ready.address] = TrafficTotals(bytesUp: 0, bytesDown: 500)
        }
        session.sampleTraffic()
        XCTAssertEqual(peer(pc.id)?.publicKey, ready.publicKey)
        session.sampleTraffic()
        XCTAssertEqual(session.usage(of: pc.id).thisMonth.total, 1_500)
    }

    /// On a full subnet the next code takes the guest's address at once: a handshake read before that
    /// was the guest's, and lists nobody.
    func testAnOldHandshakeAtAGuestsAddressClaimsNoNewCode() throws {
        for restoring in [true, false] {
            now = at(18, 0)
            var setup = WireGuardSetup.new()
            while setup.addPeer(name: "Device") != nil {}
            let guest = setup.peers[0]
            makeSession(saved: setup)
            session.syncWithHotspot()
            let old = try read(backup())
            keep(guest)
            session.openAddWindow()
            XCTAssertNil(session.wireGuardReady)
            let count = session.wireGuardPeers.count
            server.connected = [guest.address]
            now = at(18, 59, 59)
            server.afterSnapshot = { [unowned self] in now = at(19, 0) }
            if restoring {
                guard case .devicesChanged(let cut) = session.restore(old, cutOff: []) else { return XCTFail("the guest is left out") }
                XCTAssertEqual(cut.map(\.reason), [.guestTimeOver])
            } else {
                session.sampleTraffic()
            }
            XCTAssertEqual(session.wireGuardReady?.address, guest.address, "the case this is about")
            XCTAssertEqual(session.wireGuardPeers.count, count - 1, "restoring \(restoring)")
        }
    }

    func testAGoneGuestIsToldNothing() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        XCTAssertTrue(session.setLimit(ipad.id, 1_000))
        secrets.savesFail = true
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 2_000)]
        now = at(19, 0)
        session.sampleTraffic()
        XCTAssertEqual(session.limitAlerts, [])
        XCTAssertFalse(session.notifiedPeers.contains { $0.id == ipad.id })
    }

    func testGuestsWhoseTimeEndsWithAPauseAndAScheduleBothGoAndNobodyElse() throws {
        var setup = WireGuardSetup.new()
        for name in ["iPad", "Mac", "Windows PC"] { _ = try XCTUnwrap(setup.addPeer(name: name)) }
        setup.peers[0].expires = at(19, 0)
        setup.peers[0].paused = .until(at(19, 0))
        setup.peers[1].expires = at(19, 0)
        setup.peers[1].schedule = .init(days: Set(1...7), start: 19 * 60, end: 20 * 60)
        makeSession(saved: setup)
        session.syncWithHotspot()
        now = at(19, 0)
        session.watch()
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertEqual(letIn.filter { [setup.peers[0].publicKey, setup.peers[1].publicKey].contains($0) }, [])
        XCTAssertEqual(try stored().expiredGuests?.count, 2)
        XCTAssertEqual(session.limitAlerts, [])
        XCTAssertNil(session.wireGuardDeviceProblem)
    }

    /// With every address taken, the next code takes the guest's only once the server let go of it.
    func testOnAFullSubnetItsAddressLeavesTheServerBeforeTheNextCodeTakesIt() throws {
        var setup = WireGuardSetup.new()
        for n in 0..<253 { _ = try XCTUnwrap(setup.addPeer(name: "Device \(n)")) }
        let guest = setup.peers[0]
        setup.peers[0].expires = at(19, 0)
        makeSession(saved: setup)
        session.syncWithHotspot()
        XCTAssertNil(session.wireGuardReady)
        let before = server.setups.count
        now = at(19, 0)
        session.watch()
        XCTAssertEqual(session.wireGuardPeers.count, 252)
        XCTAssertEqual(session.wireGuardReady?.address, guest.address)
        let after = server.setups.dropFirst(before)
        XCTAssertFalse(after.first?.serverPeers.contains { $0.address == guest.address } ?? true)
    }

    // MARK: Saved

    func testTheTimeIsSavedInSecondsSince1970() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(secrets.data)) as? [String: Any])
        let peers = try XCTUnwrap(json["peers"] as? [[String: Any]])
        XCTAssertEqual(peers[0]["expires"] as? Double, at(19, 0).timeIntervalSince1970)
        XCTAssertNil(peers[1]["expires"])
        XCTAssertEqual(try stored().peers[0].expires, at(19, 0))
    }

    /// An unreadable time can't keep a guest on: it's paused until the person resumes it.
    func testATimeThatCantBeReadPausesTheDeviceInsteadOfKeepingItOn() throws {
        var setup = WireGuardSetup.new()
        _ = try XCTUnwrap(setup.addPeer(name: "iPad"))
        _ = try XCTUnwrap(setup.addPeer(name: "Windows PC"))
        setup.peers[0].paused = .until(at(18, 30))
        for garbage: Any in ["soon", true, ["at": 1]] {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(setup)) as? [String: Any])
            var peers = try XCTUnwrap(json["peers"] as? [[String: Any]])
            peers[0]["expires"] = garbage
            json["peers"] = peers
            makeSession(raw: try JSONSerialization.data(withJSONObject: json))
            XCTAssertTrue(devices.loaded, "\(garbage)")
            XCTAssertEqual(listed, ["iPad", "Windows PC"])
            XCTAssertNil(session.wireGuardPeers[0].expires)
            XCTAssertEqual(session.wireGuardPeers[0].paused, .byYou, "\(garbage)")
            XCTAssertNil(session.wireGuardPeers[1].paused)
            session.renameWireGuardDevice(session.wireGuardPeers[1].id, to: "PC")
            launch()
            XCTAssertEqual(session.wireGuardPeers[0].paused, .byYou)
        }
    }

    func testTheNewestHundredGuestsAreRemembered() throws {
        var setup = WireGuardSetup.new()
        _ = try XCTUnwrap(setup.addPeer(name: "iPad"))
        setup.peers[0].expires = at(17, 0)
        setup.expiredGuests = (0..<100).map { .init(id: UUID(), publicKey: Data([UInt8($0)])) }
        makeSession(saved: setup)
        session.syncWithHotspot()
        let remembered = try XCTUnwrap(stored().expiredGuests)
        XCTAssertEqual(remembered.count, 100)
        XCTAssertEqual(remembered.first?.publicKey, Data([1]))
        XCTAssertEqual(remembered.last?.publicKey, setup.peers[0].publicKey)
    }

    // MARK: Home's note once it's gone

    private func note(_ name: String?, _ count: Int, at time: Date) -> WireGuardSetup.GuestNote {
        WireGuardSetup.GuestNote(name: name, count: count, at: time)
    }

    func testAnEndedGuestLeavesANoteWithItsNameAndItsTime() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        XCTAssertNil(session.guestNote)
        now = at(9, 0, day: 19) // found days later
        session.watch()
        XCTAssertEqual(session.guestNote, note("iPad", 1, at: at(19, 0)))
        XCTAssertEqual(try stored().guestNote, session.guestNote, "saved with the removal")
        launch()
        session.syncWithHotspot()
        session.watch()
        XCTAssertEqual(session.guestNote, note("iPad", 1, at: at(19, 0)), "until Got it")
        session.dismissGuestNote()
        XCTAssertNil(session.guestNote)
        launch()
        session.watch()
        XCTAssertNil(session.guestNote, "gone after a relaunch too")
    }

    /// Tether was closed at the time, and the Keychain may be locked when it opens.
    func testAGuestThatEndedWhileTetherWasClosedLeavesItOnceTheSetupIsRead() throws {
        var setup = WireGuardSetup.new()
        _ = try XCTUnwrap(setup.addPeer(name: "iPad"))
        setup.peers[0].expires = at(17, 0)
        for locked in [false, true] {
            secrets = FlakySecrets()
            secrets.data = try JSONEncoder().encode(setup)
            secrets.failing = locked
            launch()
            session.syncWithHotspot()
            session.watch()
            if locked {
                XCTAssertNil(session.guestNote)
                secrets.failing = false
                session.watch()
            }
            XCTAssertEqual(session.guestNote, note("iPad", 1, at: at(17, 0)), "locked \(locked)")
        }
    }

    func testSeveralEndingTogetherLeaveACountAndALaterOneTakesItsPlace() throws {
        var setup = WireGuardSetup.new()
        for name in ["iPad", "Mac", "Windows PC"] { _ = try XCTUnwrap(setup.addPeer(name: name)) }
        setup.peers[0].expires = at(18, 30)
        setup.peers[1].expires = at(19, 0)
        setup.peers[2].expires = at(20, 0)
        makeSession(saved: setup)
        now = at(19, 0)
        session.watch()
        XCTAssertEqual(session.guestNote, note(nil, 2, at: at(19, 0)))
        now = at(20, 0)
        session.watch()
        XCTAssertEqual(session.guestNote, note("Windows PC", 1, at: at(20, 0)))
    }

    func testADeviceYouRemoveOrKeepLeavesNoNote() throws {
        let (ipad, pc) = try sharing()
        keep(ipad)
        keep(pc)
        XCTAssertTrue(session.removeWireGuardDevice(ipad.id))
        keep(pc, .untilTomorrow)
        now = at(19, 0) // neither time it had first
        session.watch()
        XCTAssertNil(session.guestNote)
        keep(pc, .always)
        now = at(12, 0, day: 20)
        session.watch()
        XCTAssertNil(session.guestNote)
    }

    func testARemovalThatCantBeSavedSaysSoOnceAndADismissedNoteStaysGone() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        secrets.savesFail = true
        now = at(19, 0)
        session.watch()
        XCTAssertEqual(session.guestNote, note("iPad", 1, at: at(19, 0)))
        session.watch() // tried again
        XCTAssertEqual(session.guestNote, note("iPad", 1, at: at(19, 0)))
        session.dismissGuestNote()
        XCTAssertNil(session.guestNote)
        session.watch()
        XCTAssertNil(session.guestNote, "a retry doesn't bring it back")
        secrets.savesFail = false
        session.watch()
        XCTAssertNil(session.guestNote)
        XCTAssertEqual(try stored().peers.map(\.name), ["Windows PC"])
        XCTAssertNil(try stored().guestNote)
        launch()
        session.watch()
        XCTAssertNil(session.guestNote)
    }

    /// The removal was saved, so nothing else is left to save.
    func testGotItThatCantBeSavedIsSavedByALaterCheck() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        now = at(19, 0)
        session.watch()
        secrets.savesFail = true
        session.dismissGuestNote()
        session.watch()
        XCTAssertNil(session.guestNote)
        XCTAssertNotNil(try stored().guestNote)
        secrets.savesFail = false
        session.watch()
        XCTAssertNil(try stored().guestNote)
        launch()
        session.watch()
        XCTAssertNil(session.guestNote)
    }

    func testANoteFromARemovalThatCouldntBeSavedIsSavedWithTheRetry() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        secrets.savesFail = true
        now = at(19, 0)
        session.watch()
        secrets.savesFail = false
        session.watch()
        launch()
        XCTAssertEqual(session.guestNote, note("iPad", 1, at: at(19, 0)))
    }

    /// It names a device, so it stays on this iPhone: in no backup, and through a restore.
    func testTheNoteIsInNoBackupAndStaysThroughARestore() throws {
        var setup = WireGuardSetup.new()
        _ = try XCTUnwrap(setup.addPeer(name: "Anna's laptop"))
        _ = try XCTUnwrap(setup.addPeer(name: "Windows PC"))
        setup.peers[0].expires = at(19, 0)
        makeSession(saved: setup)
        session.syncWithHotspot()
        let before = try read(backup())
        now = at(19, 0)
        session.watch()
        let file = String(decoding: try Backup.encoder.encode(backup()), as: UTF8.self)
        XCTAssertFalse(file.contains("Anna"), file)
        try restore(before)
        XCTAssertEqual(session.guestNote, note("Anna's laptop", 1, at: at(19, 0)))
        XCTAssertEqual(try stored().guestNote, session.guestNote)
    }

    func testAGuestOnlyTheBackupHadLeavesNoNote() throws {
        try sharing()
        var other = WireGuardSetup.new()
        _ = try XCTUnwrap(other.addPeer(name: "MacBook"))
        other.peers[0].expires = at(17, 0)
        try restore(TetherBackup(setup: other, settings: nil, made: at(16, 0), app: "1.20.0 (900)"))
        session.watch()
        XCTAssertNil(session.guestNote)
        XCTAssertEqual(said, [])
    }

    func testVoiceOverHearsOfItOnceAndOnlyWithHomeInFront() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        now = at(19, 0)
        session.sceneActive = false
        session.watch()
        session.announceGuestNote()
        XCTAssertEqual(said, [], "in the background")
        session.sceneActive = true
        session.homeInFront = false
        session.announceGuestNote()
        XCTAssertEqual(said, [], "behind a sheet or another screen")
        session.homeInFront = true
        session.announceGuestNote()
        session.announceGuestNote()
        session.sceneActive = false
        session.sceneActive = true
        session.announceGuestNote()
        XCTAssertEqual(said, ["iPad's guest time ended today at 7:00 PM. It was removed."])
    }

    // MARK: A time that can't be saved, said

    func testAGuestTimeThatCantBeSavedIsAnnouncedEachTime() throws {
        let (ipad, _) = try sharing()
        secrets.savesFail = true
        XCTAssertFalse(session.keepWireGuardDevice(ipad.id, for: .hour))
        XCTAssertFalse(session.keepWireGuardDevice(ipad.id, for: .hour))
        let problem = try XCTUnwrap(session.guestProblem?.text)
        XCTAssertEqual(said, [problem, problem])
        secrets.savesFail = false
        keep(ipad)
        XCTAssertEqual(said.count, 2, "a save that works says nothing")
        now = at(19, 0)
        XCTAssertFalse(session.keepWireGuardDevice(ipad.id, for: .always))
        XCTAssertEqual(said.count, 2, "nothing failed to save for a guest that's gone")
    }

    // MARK: Backup

    private func backup() throws -> TetherBackup {
        TetherBackup(setup: try XCTUnwrap(session.backupSetup), settings: nil, made: now, app: "1.20.0 (900)")
    }

    /// As the file gives it back.
    private func read(_ backup: TetherBackup) throws -> TetherBackup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(TetherBackup.self, from: Backup.encoder.encode(backup))
    }

    private func restore(_ backup: TetherBackup) throws {
        XCTAssertEqual(session.restore(backup, cutOff: session.cutOff(by: backup)), .restored)
    }

    /// A backup from before it was a guest, or from while it was one, doesn't bring it back.
    func testARestoreNeverBringsBackAGuestWhoseTimeIsUp() throws {
        let (ipad, _) = try sharing()
        let permanent = try read(backup())
        keep(ipad)
        let asGuest = try read(backup())
        now = at(19, 0)
        session.watch()
        for old in [permanent, asGuest] {
            XCTAssertEqual(session.cutOff(by: old).map(\.reason), [.guestTimeOver])
            try restore(old)
            XCTAssertEqual(listed, ["Windows PC"])
            XCTAssertFalse(letIn.contains(ipad.publicKey))
            XCTAssertEqual(try stored().expiredGuests?.map(\.publicKey), [ipad.publicKey], "kept through restore")
        }
    }

    /// Nor while its removal couldn't be saved yet.
    func testARestoreLeavesOutAGuestStillWaitingToBeRemoved() throws {
        let (ipad, _) = try sharing()
        let permanent = try read(backup())
        keep(ipad)
        secrets.savesFail = true
        now = at(19, 0)
        session.watch()
        secrets.savesFail = false
        now = at(18, 0) // the clock set back
        try restore(permanent)
        XCTAssertEqual(listed, ["Windows PC"])
    }

    func testABackupFromBeforeItsNewConfigDoesntBringItBack() throws {
        let (ipad, _) = try sharing()
        let old = try read(backup())
        keep(ipad)
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        session.sampleTraffic()
        session.closeAddWindow()
        server.connected = []
        now = at(19, 0)
        session.watch()
        try restore(old)
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertFalse(letIn.contains(ipad.publicKey))
    }

    /// Nor does leaving it out again push another guest out of the hundred remembered.
    func testRestoringARememberedGuestsOldConfigForgetsNobody() throws {
        let (ipad, _) = try sharing()
        let old = try read(backup())
        var setup = try stored()
        setup.peers.removeAll { $0.id == ipad.id }
        setup.expiredGuests = [.init(id: ipad.id, publicKey: Data("new key".utf8))] + (1..<100).map { .init(id: UUID(), publicKey: Data([UInt8($0)])) }
        makeSession(saved: setup)
        session.syncWithHotspot()
        try restore(old)
        XCTAssertEqual(listed, ["Windows PC"])
        XCTAssertEqual(try stored().expiredGuests, setup.expiredGuests)
    }

    /// Made elsewhere, and its time passed since: left out, and remembered for an older backup.
    func testABackupsGuestWhoseTimePassedIsLeftOut() throws {
        try sharing()
        var other = WireGuardSetup.new()
        let mac = try XCTUnwrap(other.addPeer(name: "MacBook"))
        let older = TetherBackup(setup: other, settings: nil, made: at(15, 0), app: "1.20.0 (900)")
        other.peers[0].expires = at(17, 0)
        let later = TetherBackup(setup: other, settings: nil, made: at(16, 0), app: "1.20.0 (900)")
        XCTAssertEqual(session.cutOff(by: later).filter { $0.reason == .guestTimeOver }.map(\.name), ["MacBook"])
        try restore(later)
        XCTAssertEqual(listed, [])
        try restore(older)
        XCTAssertEqual(listed, [])
        XCTAssertFalse(letIn.contains(mac.publicKey))
    }

    func testABackupKeepsAGuestsTime() throws {
        let (ipad, _) = try sharing()
        keep(ipad, .untilTomorrow)
        let made = try read(backup())
        makeSession(saved: .new())
        session.syncWithHotspot()
        try restore(made)
        XCTAssertEqual(peer(ipad.id)?.expires, at(6, 0, day: 18))
        now = at(6, 0, day: 18)
        session.watch()
        XCTAssertEqual(listed, ["Windows PC"])
    }

    /// This iPhone's time stays, whatever the backup says, with no host here either.
    func testADeviceHereKeepsThisIPhonesTime() throws {
        let (ipad, pc) = try sharing()
        keep(pc)
        let made = try read(backup()) // the iPad stays, the PC is a guest
        keep(ipad)
        keep(pc, .always)
        XCTAssertNil(peer(ipad.id)?.host)
        try restore(made)
        XCTAssertEqual(peer(ipad.id)?.expires, at(19, 0))
        XCTAssertNil(peer(pc.id)?.expires)
        XCTAssertEqual(listed, ["iPad", "Windows PC"])
    }

    func testABackupWithATimeThatCantBeReadIsUnreadable() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Backup.encoder.encode(backup())) as? [String: Any])
        var devices = try XCTUnwrap(json["devices"] as? [[String: Any]])
        XCTAssertEqual(devices[0]["expires"] as? Double, at(19, 0).timeIntervalSince1970)
        devices[0]["expires"] = "soon"
        json["devices"] = devices
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertThrowsError(try decoder.decode(TetherBackup.self, from: JSONSerialization.data(withJSONObject: json)))
    }

    /// A guest left out and then let go before the confirmation asks again.
    func testAGuestTimePassingBeforeTheConfirmationAsksAgain() throws {
        try sharing()
        var other = WireGuardSetup.new()
        _ = try XCTUnwrap(other.addPeer(name: "MacBook"))
        other.peers[0].expires = at(18, 30)
        let made = TetherBackup(setup: other, settings: nil, made: at(17, 0), app: "1.20.0 (900)")
        let shown = session.cutOff(by: made)
        XCTAssertEqual(shown.map(\.reason), [.notInBackup, .notInBackup])
        now = at(18, 30)
        XCTAssertEqual(session.restore(made, cutOff: shown), .devicesChanged(session.cutOff(by: made)))
        XCTAssertEqual(listed, ["iPad", "Windows PC"])
    }

    /// Its removal couldn't be saved and the clock went back: gone here, so gone in a backup too.
    func testABackupMadeAfterTheClockWentBackLeavesAGoneGuestOut() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        secrets.savesFail = true
        now = at(19, 0)
        session.watch()
        now = at(18, 30)
        XCTAssertEqual(try backup().devices.map(\.name), ["Windows PC"])
    }

    func testABackupMadeWhileAGuestWaitsToBeRemovedLeavesItOut() throws {
        let (ipad, _) = try sharing()
        keep(ipad)
        secrets.savesFail = true
        now = at(19, 0)
        session.watch()
        XCTAssertEqual(try backup().devices.map(\.name), ["Windows PC"])
    }
}

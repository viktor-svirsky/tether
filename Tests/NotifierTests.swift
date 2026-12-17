import XCTest
@testable import TetherCore

/// What Tether tells in notifications, round by round, with a fake clock and its own UserDefaults.
final class NotifierTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let ipad = WireGuardSetup.Peer(name: "iPad", publicKey: Data(), address: "10.7.0.2")
    private let pc = WireGuardSetup.Peer(name: "Windows PC", publicKey: Data(), address: "10.7.0.3")
    private let router = WireGuardSetup.Peer(name: "Router", publicKey: Data(), address: "10.7.0.4")
    private var defaults: UserDefaults!
    private var notifier: Notifier!
    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "NotifierTests")!
        defaults.removePersistentDomain(forName: "NotifierTests")
        notifier = Notifier(defaults: defaults, calendar: utc)
    }

    private func minutes(_ m: Double) -> Date { start.addingTimeInterval(m * 60) }

    /// One round in the background while sharing, unless said otherwise. Returns what it would post, as "title: body".
    @discardableResult
    private func round(at m: Double, _ connected: Set<String>, onScreen: Bool = false, hotspot: Bool = true, sharing: Bool = true,
                       devices: [WireGuardSetup.Peer]? = nil, expires: Date? = nil, idleStopped: IdleStopped? = nil,
                       keptOut: Bool = false) -> [String] {
        notifier.check(Notifier.Round(now: minutes(m), onScreen: onScreen, hotspot: hotspot, sharing: sharing,
                                      devices: devices ?? [ipad, pc, router], connected: connected, expires: expires,
                                      idleStopped: idleStopped, keptOut: keptOut))
            .map { "\($0.title): \($0.body)" }
    }

    // MARK: Devices

    func testADeviceThatConnectsIsToldByName() {
        round(at: 0, [])
        XCTAssertEqual(round(at: 0.25, ["10.7.0.2"]), ["iPad connected: It's using this iPhone's data now."])
        XCTAssertEqual(round(at: 0.5, ["10.7.0.2"]), [], "told once")
    }

    func testADeviceThatLeavesIsToldOnlyOnceItsBeenGoneThreeMinutes() {
        round(at: 0, ["10.7.0.2"])
        XCTAssertEqual(round(at: 1, []), [])
        XCTAssertEqual(round(at: 3.9, []), [], "a laptop that sleeps for a moment")
        XCTAssertEqual(round(at: 6, []), ["iPad disconnected: It left a few minutes ago."])
        XCTAssertEqual(round(at: 7, []), [])
    }

    func testADeviceThatComesBackBeforeThreeMinutesIsntTold() {
        round(at: 0, ["10.7.0.2"])
        round(at: 1, [])
        XCTAssertEqual(round(at: 2.5, ["10.7.0.2"]), [])
        round(at: 3, [])
        XCTAssertEqual(round(at: 5.5, []), [], "the 3 minutes start again")
        XCTAssertEqual(round(at: 6.5, []), ["iPad disconnected: It left a few minutes ago."])
    }

    /// A device that comes and goes posts at most once in 5 minutes. A change in between is told when the 5 minutes are up, if it still holds.
    func testADeviceThatFlapsPostsOnceInFiveMinutes() {
        round(at: 0, [])
        XCTAssertEqual(round(at: 0.5, ["10.7.0.2"]).count, 1)
        round(at: 1, [])
        XCTAssertEqual(round(at: 4.5, []), [], "gone 3 minutes, but it posted 4 minutes ago")
        XCTAssertEqual(round(at: 5.5, []), ["iPad disconnected: It left a few minutes ago."])
        XCTAssertEqual(round(at: 6, ["10.7.0.2"]), [], "back, but it posted half a minute ago")
        round(at: 7, [])
        XCTAssertEqual(round(at: 10.5, []), [], "gone again before the 5 minutes were up, so nothing changed")
    }

    func testEachDeviceHasItsOwnQuietTime() {
        round(at: 0, [])
        XCTAssertEqual(round(at: 0.5, ["10.7.0.2"]).count, 1)
        XCTAssertEqual(round(at: 0.75, ["10.7.0.2", "10.7.0.3"]), ["Windows PC connected: It's using this iPhone's data now."])
    }

    func testTwoDevicesInOneRoundPostTwice() {
        round(at: 0, [])
        XCTAssertEqual(round(at: 0.25, ["10.7.0.2", "10.7.0.3"]).count, 2)
    }

    func testANoticeReplacesTheLastOneForTheSameDevice() {
        func check(at m: Double, _ connected: Set<String>) -> [Notice] {
            notifier.check(.init(now: minutes(m), onScreen: false, hotspot: true, sharing: true, devices: [ipad], connected: connected))
        }
        _ = check(at: 0, [])
        let connected = check(at: 1, ["10.7.0.2"])
        _ = check(at: 5, [])
        let left = check(at: 10, [])
        XCTAssertEqual(connected.map(\.id), left.map(\.id))
        XCTAssertEqual(connected.map(\.kind), [.connected])
        XCTAssertEqual(left.map(\.kind), [.disconnected])
    }

    func testARenamedDeviceIsToldByItsNewName() {
        round(at: 0, [])
        var renamed = ipad
        renamed.name = "Kitchen iPad"
        XCTAssertEqual(round(at: 1, ["10.7.0.2"], devices: [renamed]), ["Kitchen iPad connected: It's using this iPhone's data now."])
    }

    /// The ready device's address is connected before it's listed. Only listed devices have a name to tell.
    func testAnAddressThatIsntADeviceIsntTold() {
        round(at: 0, [])
        XCTAssertEqual(round(at: 1, ["10.7.0.9"]), [])
    }

    // MARK: On screen

    func testNothingIsToldOnScreen() {
        round(at: 0, [], onScreen: true)
        XCTAssertEqual(round(at: 1, ["10.7.0.2"], onScreen: true), [])
        XCTAssertEqual(round(at: 10, [], onScreen: true), [])
    }

    /// The screen showed it, so leaving the screen doesn't tell it again.
    func testWhatTheScreenShowedIsntToldAfterLeavingIt() {
        round(at: 0, ["10.7.0.2"], onScreen: true)
        XCTAssertEqual(round(at: 0.25, ["10.7.0.2"]), [])
        round(at: 1, [], onScreen: true) // Not connected on screen
        XCTAssertEqual(round(at: 10, []), [])
    }

    /// The moment to ask for permission: iOS shows the question only while Tether is on screen.
    func testOnScreenItSaysWhenItWouldHaveTold() {
        round(at: 0, [], onScreen: true)
        XCTAssertFalse(notifier.wouldTell)
        round(at: 1, ["10.7.0.2"], onScreen: true)
        XCTAssertTrue(notifier.wouldTell, "a device connected")
        round(at: 1.25, ["10.7.0.2"], onScreen: true)
        XCTAssertFalse(notifier.wouldTell, "only the round it happened in")
        round(at: 2, ["10.7.0.2"])
        round(at: 2.25, [])
        XCTAssertFalse(notifier.wouldTell, "not in the background, which posts instead")
    }

    /// A device added with the QR code is listed in the same round it's first seen connected.
    func testADeviceAddedOnScreenWouldHaveBeenTold() {
        round(at: 0, ["10.7.0.2"], onScreen: true, devices: [ipad])
        round(at: 1, ["10.7.0.2"], onScreen: true, devices: [ipad, pc])
        XCTAssertFalse(notifier.wouldTell, "listed but not connected")
        round(at: 2, ["10.7.0.2", "10.7.0.4"], onScreen: true, devices: [ipad, pc, router])
        XCTAssertTrue(notifier.wouldTell, "listed and connected at once")
    }

    func testASwitchedOffKindWouldTellNothing() {
        defaults.set(false, forKey: NoticeKind.connected.key)
        round(at: 0, [], onScreen: true)
        round(at: 1, ["10.7.0.2"], onScreen: true)
        XCTAssertFalse(notifier.wouldTell)
    }

    func testAChangeAfterLeavingTheScreenIsTold() {
        round(at: 0, ["10.7.0.2"], onScreen: true)
        round(at: 1, ["10.7.0.2"])
        XCTAssertEqual(round(at: 2, []), [])
        XCTAssertEqual(round(at: 5, []), ["iPad disconnected: It left a few minutes ago."])
    }

    // MARK: Switches

    func testEveryKindIsOnByDefault() {
        XCTAssertTrue(NoticeKind.allCases.allSatisfy { $0.isOn(in: defaults) })
    }

    func testASwitchedOffKindPostsNothing() {
        defaults.set(false, forKey: NoticeKind.connected.key)
        round(at: 0, [])
        XCTAssertEqual(round(at: 1, ["10.7.0.2"]), [])
        round(at: 2, [])
        XCTAssertEqual(round(at: 5, []), ["iPad disconnected: It left a few minutes ago."],
                       "a switched-off notice starts no quiet time, and the device still counts as connected")
    }

    func testTheSwitchesAreSavedUnderTheirOwnKeys() {
        XCTAssertEqual(NoticeKind.allCases.map(\.key), ["notify.connected", "notify.disconnected", "notify.sharingStopped", "notify.idleStopped", "notify.lowBattery", "notify.limit", "notify.closed", "notify.expiring"])
    }

    /// A device that's connected when Tether starts isn't news, on screen or off. The question
    /// waits for something that happens, not for launch.
    func testADeviceAlreadyConnectedAtLaunchIsntAnEvent() {
        XCTAssertEqual(round(at: 0, ["10.7.0.2"], onScreen: true), [])
        XCTAssertFalse(notifier.wouldTell)
        XCTAssertEqual(round(at: 0.25, ["10.7.0.2"]), [])
    }

    func testADeviceAlreadyConnectedAtABackgroundLaunchIsntTold() {
        XCTAssertEqual(round(at: 0, ["10.7.0.2"]), [])
        round(at: 1, [])
        XCTAssertEqual(round(at: 4, []), ["iPad disconnected: It left a few minutes ago."], "but its leaving is")
    }

    func testADisconnectOnScreenWouldHaveBeenTold() {
        round(at: 0, ["10.7.0.2"], onScreen: true)
        round(at: 0.25, [], onScreen: true)
        XCTAssertTrue(notifier.wouldTell)
    }

    func testADisconnectOnScreenWithItsSwitchOffWouldTellNothing() {
        defaults.set(false, forKey: NoticeKind.disconnected.key)
        round(at: 0, ["10.7.0.2"], onScreen: true)
        round(at: 0.25, [], onScreen: true)
        XCTAssertFalse(notifier.wouldTell)
    }

    /// A clock set back leaves times in the future. They count as long ago, so nothing waits on them.
    func testAClockSetBackDoesntHoldANotice() {
        round(at: 60, [])
        round(at: 60.25, ["10.7.0.2"]) // told at 60.25
        XCTAssertEqual(round(at: 0, []), [])
        XCTAssertEqual(round(at: 3.5, []), ["iPad disconnected: It left a few minutes ago."])
    }

    // MARK: Sharing stops

    /// The hotspot's network also goes when the last device leaves it, so Tether can't tell the hotspot
    /// turned off from a laptop that left. Each device that was connected is told as disconnected,
    /// which is true either way, as long after as one device leaving is.
    func testWhenTheHotspotGoesEachDeviceIsToldAsDisconnected() {
        round(at: 0, ["10.7.0.2", "10.7.0.3"])
        XCTAssertEqual(round(at: 1, [], hotspot: false, sharing: false), [])
        XCTAssertEqual(round(at: 3.9, [], hotspot: false, sharing: false), [])
        XCTAssertEqual(round(at: 4, [], hotspot: false, sharing: false),
                       ["iPad disconnected: It left a few minutes ago.", "Windows PC disconnected: It left a few minutes ago."])
        XCTAssertEqual(round(at: 5, [], hotspot: false, sharing: false), [], "told once")
        XCTAssertEqual(round(at: 20, [], hotspot: false, sharing: false), [])
    }

    func testAHotspotThatComesBackWithinThreeMinutesIsntTold() {
        round(at: 0, ["10.7.0.2"])
        round(at: 0.25, [], hotspot: false, sharing: false)
        XCTAssertEqual(round(at: 2.75, [], hotspot: false, sharing: false), [])
        XCTAssertEqual(round(at: 3, []), [], "the device is still within its 3 minutes")
        XCTAssertEqual(round(at: 3.5, ["10.7.0.2"]), [], "it never left as far as the owner knows")
    }

    func testSharingThatStopsWithNobodyConnectedIsntTold() {
        round(at: 0, [])
        round(at: 1, [], hotspot: false, sharing: false)
        XCTAssertEqual(round(at: 5, [], hotspot: false, sharing: false), [])
    }

    func testAWireGuardProblemSaysToOpenTether() {
        round(at: 0, ["10.7.0.2"])
        round(at: 1, [], sharing: false)
        XCTAssertEqual(round(at: 2, [], sharing: false),
                       ["Sharing stopped: WireGuard stopped while iPad was connected. Open Tether to see why."])
    }

    func testTwoDevicesAreNamed() {
        round(at: 0, ["10.7.0.2", "10.7.0.3"])
        round(at: 1, [], sharing: false)
        XCTAssertEqual(round(at: 2, [], sharing: false),
                       ["Sharing stopped: WireGuard stopped while iPad and Windows PC were connected. Open Tether to see why."])
    }

    /// One device posts at most once in 5 minutes, the hotspot going included.
    func testWhenTheHotspotGoesADeviceToldRecentlyWaitsForItsQuietTime() {
        round(at: 0, [])
        round(at: 0.25, ["10.7.0.2"]) // told connected
        round(at: 0.5, [], hotspot: false, sharing: false)
        XCTAssertEqual(round(at: 3.5, [], hotspot: false, sharing: false), [])
        XCTAssertEqual(round(at: 5.25, [], hotspot: false, sharing: false), ["iPad disconnected: It left a few minutes ago."])
        XCTAssertEqual(round(at: 6, [], hotspot: false, sharing: false), [])
    }

    func testThreeDevicesAreCounted() {
        round(at: 0, ["10.7.0.2", "10.7.0.3", "10.7.0.4"])
        round(at: 1, [], sharing: false)
        XCTAssertEqual(round(at: 2, [], sharing: false),
                       ["Sharing stopped: WireGuard stopped while 3 devices were connected. Open Tether to see why."])
    }

    /// One that left 2 minutes ago still counts: the owner was never told it left.
    func testADeviceInItsThreeMinutesCountsAsConnected() {
        round(at: 0, ["10.7.0.2", "10.7.0.3"])
        round(at: 1, ["10.7.0.2"])
        round(at: 3, [], hotspot: false, sharing: false)
        XCTAssertEqual(round(at: 6, [], hotspot: false, sharing: false),
                       ["iPad disconnected: It left a few minutes ago.", "Windows PC disconnected: It left a few minutes ago."])
    }

    /// Its disconnected notice starts its quiet time like any other.
    func testAfterAStopEachDeviceThatComesBackIsTold() {
        round(at: 0, ["10.7.0.2"])
        round(at: 1, [], hotspot: false, sharing: false)
        round(at: 4, [], hotspot: false, sharing: false)
        XCTAssertEqual(round(at: 8, ["10.7.0.2"]), [], "within 5 minutes of its last notice")
        XCTAssertEqual(round(at: 9, ["10.7.0.2"]), ["iPad connected: It's using this iPhone's data now."])
    }

    func testAStopOnScreenIsntTold() {
        round(at: 0, ["10.7.0.2"])
        round(at: 1, [], onScreen: true, hotspot: false, sharing: false)
        XCTAssertTrue(notifier.wouldTell)
        XCTAssertEqual(round(at: 5, [], onScreen: true, hotspot: false, sharing: false), [])
        XCTAssertEqual(round(at: 6, [], hotspot: false, sharing: false), [])
    }

    /// The screen showed it stopped, so leaving the screen before the wait is up tells nothing.
    func testAStopSeenOnScreenIsntToldAfterLeaving() {
        round(at: 0, ["10.7.0.2"])
        round(at: 0.25, [], hotspot: false, sharing: false)
        round(at: 0.5, [], onScreen: true, hotspot: false, sharing: false)
        XCTAssertEqual(round(at: 0.75, [], hotspot: false, sharing: false), [])
        XCTAssertEqual(round(at: 5, [], hotspot: false, sharing: false), [])
    }

    func testAStopWithItsSwitchOffIsntTold() {
        defaults.set(false, forKey: NoticeKind.sharingStopped.key)
        round(at: 0, ["10.7.0.2"])
        round(at: 1, [], sharing: false)
        XCTAssertEqual(round(at: 5, [], sharing: false), [])
        XCTAssertEqual(round(at: 20, [], sharing: false), [], "and the device isn't told as gone instead")
    }

    func testAHotspotThatGoesWithDisconnectedSwitchedOffIsntTold() {
        defaults.set(false, forKey: NoticeKind.disconnected.key)
        round(at: 0, ["10.7.0.2"])
        round(at: 1, [], hotspot: false, sharing: false)
        XCTAssertEqual(round(at: 5, [], hotspot: false, sharing: false), [])
    }

    // MARK: The build expiring

    private func day(_ d: Int, _ hour: Int = 12) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 10, day: d, hour: hour))!
    }

    @discardableResult
    private func expiryRound(at now: Date, expires: Date, installed: Date? = nil, onScreen: Bool = false) -> [String] {
        notifier.check(Notifier.Round(now: now, onScreen: onScreen, hotspot: false, sharing: false, devices: [], connected: [], expires: expires,
                                      installed: installed))
            .map { "\($0.title): \($0.body)" }
    }

    // MARK: Only share through a VPN

    /// A device that connects while no VPN is on gets nothing through, so it's told once one is.
    func testADeviceKeptOutWithoutAVPNIsToldOnceItGetsThrough() {
        round(at: 0, [])
        XCTAssertEqual(round(at: 1, [ipad.address], keptOut: true), [])
        XCTAssertEqual(round(at: 5, [ipad.address], keptOut: true), [])
        XCTAssertEqual(round(at: 6, [ipad.address]).count, 1)
    }

    /// A device that leaves while kept out is told as gone from when it left, not from when the VPN
    /// came back.
    func testADeviceThatLeftWhileKeptOutIsToldFromWhenItLeft() {
        round(at: 0, [])
        XCTAssertEqual(round(at: 1, [ipad.address]).count, 1)
        XCTAssertEqual(round(at: 10, [ipad.address], keptOut: true), [])
        XCTAssertEqual(round(at: 11, [], keptOut: true), [], "it left, and nothing is told while kept out")
        XCTAssertEqual(round(at: 20, []), ["iPad disconnected: It left a few minutes ago."], "long gone by now")
    }

    /// One gone before, back while kept out, and gone again as the VPN returns waits its minutes anew.
    func testADeviceBackWhileKeptOutIsNotToldAsGoneFromBefore() {
        round(at: 0, [])
        XCTAssertEqual(round(at: 1, [ipad.address]).count, 1)
        XCTAssertEqual(round(at: 10, [], keptOut: true), [])
        XCTAssertEqual(round(at: 15, [ipad.address], keptOut: true), [])
        XCTAssertEqual(round(at: 16, []), [], "gone a moment ago, not since minute 10")
    }

    // MARK: Stopping when idle

    /// Stop on a widget is the person's own doing, so nothing is told.
    func testAStopFromAWidgetIsNotTold() {
        round(at: 0, [])
        let stopped = IdleStopped(at: minutes(5), after: .never, byYou: true)
        XCTAssertEqual(round(at: 5, [], sharing: false, idleStopped: stopped), [])
        XCTAssertEqual(round(at: 15, [], sharing: false, idleStopped: stopped), [])
    }

    /// Also with a device connected before it, which an unasked stop tells as a problem.
    func testAStopFromAWidgetWithADeviceConnectedIsNotTold() {
        round(at: 0, [])
        round(at: 1, [ipad.address])
        round(at: 4, [ipad.address])
        let stopped = IdleStopped(at: minutes(5), after: .never, byYou: true)
        XCTAssertEqual(round(at: 5, [], sharing: false, idleStopped: stopped), [])
        XCTAssertEqual(round(at: 7, [], sharing: false, idleStopped: stopped), [])
        XCTAssertEqual(round(at: 30, [], sharing: false, idleStopped: stopped), [])
    }

    /// Sharing stopped after the set time with nobody connected (#76): told once, with the time.
    func testSharingStoppedWhileIdleIsToldOnce() {
        round(at: 0, [])
        let stopped = IdleStopped(at: minutes(30), after: .thirtyMinutes)
        XCTAssertEqual(round(at: 30, [], sharing: false, idleStopped: stopped),
                       ["Sharing stopped while idle: No device was connected for 30 minutes. Open Tether to share again."])
        XCTAssertEqual(round(at: 30.25, [], sharing: false, idleStopped: stopped), [], "once")
        XCTAssertEqual(round(at: 40, [], sharing: false, idleStopped: stopped), [], "and not as a problem a minute later")
        let again = IdleStopped(at: minutes(120), after: .oneHour)
        XCTAssertEqual(round(at: 120, [], sharing: false, idleStopped: again),
                       ["Sharing stopped while idle: No device was connected for 1 hour. Open Tether to share again."],
                       "a later stop is told too")
    }

    func testSharingStoppedWhileIdleHasItsOwnSwitch() {
        XCTAssertEqual(NoticeKind.idleStopped.label, "Sharing stops while idle")
        defaults.set(false, forKey: NoticeKind.idleStopped.key)
        XCTAssertEqual(round(at: 30, [], sharing: false, idleStopped: IdleStopped(at: minutes(30), after: .tenMinutes)), [])
    }

    // MARK: Stopping at low battery

    /// Stopped at the battery level (#311): told once, with the level, and not as a problem.
    func testSharingStoppedAtLowBatteryIsToldOnce() {
        round(at: 0, [])
        round(at: 1, [ipad.address])
        round(at: 4, [ipad.address])
        let stopped = IdleStopped(at: minutes(5), after: .never, lowBattery: .twenty)
        XCTAssertEqual(round(at: 5, [], sharing: false, idleStopped: stopped),
                       ["Sharing stopped at low battery: The battery reached 20%. Open Tether to share again."])
        XCTAssertEqual(round(at: 5.25, [], sharing: false, idleStopped: stopped), [], "once")
        XCTAssertEqual(round(at: 30, [], sharing: false, idleStopped: stopped), [],
                       "the iPad that was connected isn't told as a problem: the notice said why")
    }

    /// Stopped when unplugged (#362): says so, not a percent, behind the low battery switch.
    func testSharingStoppedWhenUnpluggedIsToldOnce() {
        round(at: 0, [])
        round(at: 1, [ipad.address])
        let stopped = IdleStopped(at: minutes(5), after: .never, lowBattery: .unplugged, batteryPercent: 80)
        XCTAssertEqual(round(at: 5, [], sharing: false, idleStopped: stopped),
                       ["Sharing stopped when unplugged: The iPhone isn't charging. Open Tether to share again."])
        XCTAssertEqual(round(at: 5.25, [], sharing: false, idleStopped: stopped), [], "once")
        XCTAssertEqual(round(at: 30, [], sharing: false, idleStopped: stopped), [], "the iPad isn't told as a problem")
        defaults.set(false, forKey: NoticeKind.lowBattery.key)
        XCTAssertEqual(round(at: 31, [], sharing: false, idleStopped: IdleStopped(at: minutes(31), after: .never, lowBattery: .unplugged)), [],
                       "the low battery switch")
    }

    func testSharingStoppedAtLowBatteryHasItsOwnSwitch() {
        XCTAssertEqual(NoticeKind.lowBattery.label, "Sharing stops at low battery")
        XCTAssertTrue(NoticeKind.lowBattery.isOn(in: defaults), "on until turned off")
        defaults.set(false, forKey: NoticeKind.lowBattery.key)
        XCTAssertEqual(round(at: 5, [], sharing: false, idleStopped: IdleStopped(at: minutes(5), after: .never, lowBattery: .ten)), [])
        XCTAssertEqual(round(at: 6, [], sharing: false, idleStopped: IdleStopped(at: minutes(6), after: .tenMinutes)),
                       ["Sharing stopped while idle: No device was connected for 10 minutes. Open Tether to share again."],
                       "the idle stop keeps its own")
    }

    func testTheBuildExpiringIsToldOnceADay() {
        let expires = day(26, 9)
        XCTAssertEqual(expiryRound(at: day(22), expires: expires), [], "more than 3 days left")
        XCTAssertEqual(expiryRound(at: day(23, 10), expires: expires),
                       ["Tether may stop opening in 3 days: It will if it hasn't been refreshed since this copy was signed. Refresh it in SideStore or AltStore, or reinstall it, before then."])
        XCTAssertEqual(expiryRound(at: day(23, 22), expires: expires), [], "once a day")
        XCTAssertEqual(expiryRound(at: day(25, 1), expires: expires),
                       ["Tether may stop opening tomorrow: It will if it hasn't been refreshed since this copy was signed. Refresh it in SideStore or AltStore, or reinstall it, before then."])
        XCTAssertEqual(expiryRound(at: day(26, 7), expires: expires),
                       ["Tether may stop opening today: It will if it hasn't been refreshed since this copy was signed. Refresh it in SideStore or AltStore, or reinstall it, before then."])
    }

    /// A refresh in SideStore or AltStore leaves the bundle's profile as it was, so the notice names
    /// the day this copy was signed: refreshed since then, it doesn't apply (#424).
    func testTheExpiryNoticeNamesTheSigningDay() {
        XCTAssertEqual(expiryRound(at: day(25, 1), expires: day(26, 9), installed: day(19, 9)),
                       ["Tether may stop opening tomorrow: It will if it hasn't been refreshed since \(AppExpiry.signedDay(day(19, 9), calendar: utc)). Refresh it in SideStore or AltStore, or reinstall it, before then."])
    }

    /// Built without a calendar, as the app does, the notifier follows a time zone change made after
    /// launch: it's the 25th in London, and still the 24th in New York (#163).
    func testTheExpiryDayFollowsATimeZoneChange() throws {
        let before = NSTimeZone.default
        defer { NSTimeZone.default = before }
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        notifier = Notifier(defaults: defaults)
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        var london = Calendar(identifier: .gregorian)
        london.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        let now = try XCTUnwrap(london.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 0, minute: 30)))
        let expires = try XCTUnwrap(london.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 20)))
        XCTAssertEqual(expiryRound(at: now, expires: expires), ["Tether may stop opening today: It will if it hasn't been refreshed since this copy was signed. Refresh it in SideStore or AltStore, or reinstall it, before then."])
    }

    func testTheDayToldIsSavedForTheNextLaunch() {
        expiryRound(at: day(24), expires: day(26))
        notifier = Notifier(defaults: defaults, calendar: utc)
        XCTAssertEqual(expiryRound(at: day(24, 20), expires: day(26)), [])
    }

    func testADayTheScreenShowedTheWarningIsntToldAgain() {
        XCTAssertEqual(expiryRound(at: day(24, 9), expires: day(26), onScreen: true), [])
        XCTAssertEqual(expiryRound(at: day(24, 20), expires: day(26)), [])
        XCTAssertEqual(expiryRound(at: day(25, 9), expires: day(26)).count, 1)
    }

    func testNoExpiryNoticeWithoutAProfileOrWithItsSwitchOff() {
        XCTAssertEqual(notifier.check(.init(now: day(24), onScreen: false, hotspot: false, sharing: false, devices: [], connected: [])), [])
        defaults.set(false, forKey: NoticeKind.expiring.key)
        XCTAssertEqual(expiryRound(at: day(24), expires: day(26)), [])
        defaults.set(true, forKey: NoticeKind.expiring.key)
        XCTAssertEqual(expiryRound(at: day(24, 13), expires: day(26)).count, 1, "turned on later the same day")
    }

    /// The shared log says what kind of notice went out, not its title, which names the device (#162).
    func testANoticeLogLineNamesNoDevice() {
        let notice = Notice(kind: .connected, id: "x", title: "Anna's MacBook connected", body: "")
        XCTAssertEqual(notice.logLine, "notice: connected")
    }
}

/// Asking for permission and posting, with a fake notification center.
@MainActor
final class NoticePosterTests: XCTestCase {
    private let notice = Notice(kind: .connected, id: "device.1", title: "iPad connected", body: "")

    func testAllowedPostsWithoutAsking() async {
        let center = FakeNoticeCenter(.allowed)
        await NoticePoster(center: center).post([notice])
        XCTAssertEqual(center.asked, 0)
        XCTAssertEqual(center.added, [notice])
    }

    /// Posting happens in the background, where iOS can't show the question.
    func testNotAskedYetPostsNothingAndDoesntAsk() async {
        let center = FakeNoticeCenter(.notAsked, answer: true)
        await NoticePoster(center: center).post([notice])
        XCTAssertEqual(center.asked, 0)
        XCTAssertEqual(center.added, [])
    }

    func testDeniedPostsNothing() async {
        let center = FakeNoticeCenter(.denied)
        await NoticePoster(center: center).post([notice])
        XCTAssertEqual(center.added, [])
    }

    func testAskingOnScreenAsksOnceThenPosts() async {
        let center = FakeNoticeCenter(.notAsked, answer: true)
        let poster = NoticePoster(center: center)
        await poster.askIfNotAsked()
        await poster.askIfNotAsked()
        XCTAssertEqual(center.asked, 1)
        await poster.post([notice])
        XCTAssertEqual(center.added, [notice])
    }

    /// After a no iOS never shows the question again, and Tether doesn't try.
    func testAfterANoItNeverAsksOrPostsAgain() async {
        let center = FakeNoticeCenter(.notAsked, answer: false)
        let poster = NoticePoster(center: center)
        await poster.askIfNotAsked()
        await poster.askIfNotAsked()
        await poster.post([notice])
        XCTAssertEqual(center.asked, 1)
        XCTAssertEqual(center.added, [])
    }

    func testAllowedOrDeniedIsntAskedAgain() async {
        for state in [NoticePermission.allowed, .denied] {
            let center = FakeNoticeCenter(state)
            await NoticePoster(center: center).askIfNotAsked()
            XCTAssertEqual(center.asked, 0, "\(state)")
        }
    }

    /// Two rounds in a row that would tell something while the question is up ask once.
    func testRoundsWhileAskingShareOneQuestion() async {
        let center = FakeNoticeCenter(.notAsked, answer: true)
        center.holdAnswer = true
        let poster = NoticePoster(center: center)
        async let first: Void = poster.askIfNotAsked()
        async let second: Void = poster.askIfNotAsked()
        while center.asked == 0 { await Task.yield() }
        for _ in 0..<10 { await Task.yield() } // the second one reaches the question too
        center.release()
        _ = await (first, second)
        XCTAssertEqual(center.asked, 1)
    }

    func testNothingToTellChecksNothing() async {
        let center = FakeNoticeCenter(.allowed)
        await NoticePoster(center: center).post([])
        XCTAssertEqual(center.checked, 0)
    }
}

/// The notification that waits while Tether shares, see `ClosedAlarm`.
final class ClosedAlarmTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var alarm = ClosedAlarm()

    private func check(_ s: TimeInterval, sharing: Bool = true, on: Bool = true) -> ClosedAlarm.Action {
        alarm.check(now: start.addingTimeInterval(s), sharing: sharing, on: on)
    }

    func testWhileSharingItIsPushedBackEveryMinute() {
        XCTAssertEqual(check(0), .set(after: ClosedAlarm.delay))
        XCTAssertEqual(check(15), .none)
        XCTAssertEqual(check(59), .none)
        XCTAssertEqual(check(60), .set(after: ClosedAlarm.delay))
        XCTAssertEqual(check(75), .none)
        XCTAssertGreaterThan(ClosedAlarm.delay, ClosedAlarm.pushBackEvery + 60, "a late round in the background mustn't let it fire")
    }

    func testSharingThatStopsTakesItAwayOnce() {
        _ = check(0)
        XCTAssertEqual(check(15, sharing: false), .clear)
        XCTAssertEqual(check(30, sharing: false), .none)
        XCTAssertEqual(check(45), .set(after: ClosedAlarm.delay), "sharing again")
    }

    /// A launch takes away one left by the Tether that iOS ended, before or after it showed.
    func testTheFirstRoundTakesAwayALeftoverOne() {
        XCTAssertEqual(check(0, sharing: false), .clear)
        XCTAssertEqual(check(15, sharing: false), .none)
    }

    func testItsSwitchTurnedOffTakesItAway() {
        _ = check(0)
        XCTAssertEqual(check(15, on: false), .clear)
        XCTAssertEqual(check(30, on: false), .none)
        XCTAssertEqual(check(45), .set(after: ClosedAlarm.delay))
    }

    func testAClockSetBackPushesItBack() {
        _ = check(0)
        XCTAssertEqual(check(-600), .set(after: ClosedAlarm.delay))
    }
}

@MainActor
final class ClosedAlarmPostingTests: XCTestCase {
    private func run(_ actions: [ClosedAlarm.Action], _ center: FakeNoticeCenter) async {
        let poster = NoticePoster(center: center)
        for action in actions { poster.queue(action) }
        await poster.alarmDone()
    }

    func testAllowedItWaits() async {
        let center = FakeNoticeCenter(.allowed)
        await run([.set(after: 180)], center)
        XCTAssertEqual(center.calls, ["schedule closed 180"])
        XCTAssertEqual(center.scheduled.map(\.notice), [ClosedAlarm.notice])
    }

    func testWithoutPermissionNothingWaits() async {
        for state in [NoticePermission.notAsked, .denied] {
            let center = FakeNoticeCenter(state)
            await run([.set(after: 180)], center)
            XCTAssertEqual(center.calls, [], "\(state)")
            XCTAssertEqual(center.asked, 0, "\(state)")
        }
    }

    func testClearTakesItAwayWhateverThePermission() async {
        let center = FakeNoticeCenter(.denied)
        await run([.clear, .none], center)
        XCTAssertEqual(center.calls, ["remove closed"])
    }

    /// A set that waits for the permission still comes before the clear queued after it, so nothing
    /// is left waiting once sharing stopped.
    func testActionsHappenInTheOrderTheyCame() async {
        let center = FakeNoticeCenter(.allowed)
        center.slowPermission = true
        await run([.set(after: 180), .clear, .set(after: 180), .clear], center)
        XCTAssertEqual(center.calls, ["schedule closed 180", "remove closed", "schedule closed 180", "remove closed"])
    }

    func testItsWordsSayWhatHappened() {
        XCTAssertEqual(ClosedAlarm.notice.kind, .closed)
        XCTAssertEqual(ClosedAlarm.notice.title, "Tether stopped sharing")
        XCTAssertEqual(ClosedAlarm.notice.body, "Connections through Tether stop until it runs again.")
        XCTAssertEqual(NoticeKind.closed.label, "iOS stops Tether in the background")
    }
}

/// Settings' Notifications row (M6), and Home's note that offers notifications instead of iOS asking
/// by itself (M7).
final class NoticeOfferTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        defaults = UserDefaults(suiteName: "NoticeOfferTests")
        defaults.removePersistentDomain(forName: "NoticeOfferTests")
    }

    func testTheRowSaysHowManyAreOnOrWhyNone() {
        XCTAssertEqual(NoticeKind.allCases.count, 8)
        XCTAssertEqual(NoticeKind.summary(.allowed, defaults: defaults), "8 on")
        defaults.set(false, forKey: NoticeKind.connected.key)
        defaults.set(false, forKey: NoticeKind.closed.key)
        XCTAssertEqual(NoticeKind.summary(.allowed, defaults: defaults), "6 on")
        XCTAssertEqual(NoticeKind.summary(.notAsked, defaults: defaults), "Not allowed yet")
        XCTAssertEqual(NoticeKind.summary(.denied, defaults: defaults), "Off in iOS Settings")
    }

    /// Only when there's something to tell and iOS never asked, and never again after Not now.
    func testTheNoteShowsOnlyWhenItCanBeAnswered() {
        XCTAssertTrue(NoticeOffer.shows(wouldTell: true, permission: .notAsked, defaults: defaults))
        XCTAssertFalse(NoticeOffer.shows(wouldTell: false, permission: .notAsked, defaults: defaults), "nothing to tell yet")
        XCTAssertFalse(NoticeOffer.shows(wouldTell: true, permission: .allowed, defaults: defaults))
        XCTAssertFalse(NoticeOffer.shows(wouldTell: true, permission: .denied, defaults: defaults), "iOS never asks twice")
        NoticeOffer.decline(in: defaults)
        XCTAssertFalse(NoticeOffer.shows(wouldTell: true, permission: .notAsked, defaults: defaults), "Not now is for good")
    }
}

/// The system's notification center, with the permission a test sets and the user's answer to the question.
@MainActor
final class FakeNoticeCenter: NoticeCenter {
    private var state: NoticePermission
    private let answer: Bool
    /// Keeps the question up until `release()`.
    var holdAnswer = false
    private var waiting: CheckedContinuation<Void, Never>?
    private(set) var checked = 0
    private(set) var asked = 0
    private(set) var added: [Notice] = []
    private(set) var scheduled: [(notice: Notice, after: TimeInterval)] = []
    /// Schedules and removals, in order.
    private(set) var calls: [String] = []
    /// permission() lets other tasks run first, the way the real one waits on the system.
    var slowPermission = false

    init(_ state: NoticePermission, answer: Bool = false) {
        self.state = state
        self.answer = answer
    }

    func permission() async -> NoticePermission {
        if slowPermission { for _ in 0..<20 { await Task.yield() } }
        checked += 1
        return state
    }

    func ask() async -> Bool {
        asked += 1
        if holdAnswer { await withCheckedContinuation { waiting = $0 } }
        state = answer ? .allowed : .denied
        return answer
    }

    func release() {
        waiting?.resume()
        waiting = nil
    }

    func add(_ notice: Notice) async {
        added.append(notice)
    }

    func schedule(_ notice: Notice, after: TimeInterval) async {
        scheduled.append((notice, after))
        calls.append("schedule \(notice.id) \(Int(after))")
    }

    func remove(_ id: String) {
        calls.append("remove \(id)")
    }
}

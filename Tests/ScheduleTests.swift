import XCTest
@testable import TetherCore

/// A device's or the proxy's schedule (#347): the windows it pauses in, the pause the session makes
/// and lifts by them, what a person's pause or resume keeps, and what's saved and backed up.
@MainActor
final class ScheduleTests: XCTestCase {
    private typealias Schedule = WireGuardSetup.Schedule

    private let hotspot = "172.20.10.1"
    private let locale = Locale(identifier: "en_US")
    private var calendar = ScheduleTests.calendar("America/New_York")
    private var now = Date()
    private var server: FakeServer!
    private var secrets: FlakySecrets!
    private var devices: WireGuardDevices!
    private var session: HotspotSession!
    private let usageDefaults: UserDefaults = {
        let d = UserDefaults(suiteName: "ScheduleTests")!
        d.removePersistentDomain(forName: "ScheduleTests")
        return d
    }()

    private static func calendar(_ timeZone: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: timeZone)!
        return c
    }

    /// 10 November 2026 is a Tuesday.
    private func at(_ hour: Int, _ minute: Int, day: Int = 10, month: Int = 11) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }

    private let everyDay = Set(1...7)
    /// 22:00 to 07:00, every day.
    private var night: Schedule { Schedule(days: everyDay, start: 22 * 60, end: 7 * 60) }
    /// The window that starts on the 10th.
    private var tonightEnd: Date { at(7, 0, day: 11) }

    private func makeSession() {
        server = FakeServer()
        devices = WireGuardDevices(secrets: secrets)
        session = HotspotSession(devices: devices, server: server, keepAlive: FakeSound(), page: FakePage(),
                                 sceneActive: true, hotspotAddress: { [unowned self] in hotspot },
                                 usageDefaults: usageDefaults, calendar: calendar, now: { [unowned self] in now })
        session.syncWithHotspot()
    }

    /// A session with one listed device, connected, at 3:15 PM on 10 November.
    private func iPad() throws -> WireGuardSetup.Peer {
        now = at(15, 15)
        secrets = FlakySecrets()
        usageDefaults.removePersistentDomain(forName: "ScheduleTests")
        makeSession()
        let peer = try XCTUnwrap(devices.connectReady())
        server.connected = [peer.address]
        session.sampleTraffic()
        return peer
    }

    private func saved(_ peer: WireGuardSetup.Peer) -> WireGuardSetup.Peer? {
        WireGuardDevices(secrets: secrets).setup.peers.first { $0.id == peer.id }
    }

    private func pause(of peer: WireGuardSetup.Peer) -> WireGuardSetup.Pause? {
        session.wireGuardPeers.first { $0.id == peer.id }?.paused
    }

    private func sent(_ peer: WireGuardSetup.Peer, in setup: WireGuardSetup? = nil) -> WireGuardSetup.Pause? {
        (setup ?? server.lastSetup)?.serverPeers.first { $0.id == peer.id }?.paused
    }

    /// The clock moves on and the sampler reads.
    private func pass(to date: Date) {
        now = date
        session.sampleTraffic()
    }

    // MARK: The windows

    func testAWindowHoldsFromItsStartToJustBeforeItsEnd() {
        let office = Schedule(days: [3], start: 9 * 60, end: 17 * 60)
        let window = DateInterval(start: at(9, 0), end: at(17, 0))
        XCTAssertNil(office.window(at: at(8, 59), calendar: calendar))
        XCTAssertEqual(office.window(at: at(9, 0), calendar: calendar), window)
        XCTAssertEqual(office.window(at: at(16, 59).addingTimeInterval(59), calendar: calendar), window)
        XCTAssertNil(office.window(at: at(17, 0), calendar: calendar), "its end is out")
        XCTAssertNil(office.window(at: at(12, 0, day: 11), calendar: calendar), "not a Wednesday")
    }

    func testAWindowPastMidnightBelongsToTheDayItStartsOn() {
        let tuesday = Schedule(days: [3], start: 22 * 60, end: 7 * 60)
        let window = DateInterval(start: at(22, 0), end: at(7, 0, day: 11))
        XCTAssertEqual(tuesday.window(at: at(23, 0), calendar: calendar), window)
        XCTAssertEqual(tuesday.window(at: at(6, 59, day: 11), calendar: calendar), window)
        XCTAssertNil(tuesday.window(at: at(7, 0, day: 11), calendar: calendar))
        XCTAssertNil(tuesday.window(at: at(22, 30, day: 11), calendar: calendar), "Wednesday isn't picked")
        XCTAssertNil(tuesday.window(at: at(6, 0), calendar: calendar), "that was Monday's night")
    }

    func testAScheduleThatMakesNoSenseHasNoWindow() {
        for schedule in [Schedule(days: everyDay, start: 60, end: 60), Schedule(days: [], start: 0, end: 60),
                         Schedule(days: [8], start: 0, end: 60), Schedule(days: everyDay, start: -1, end: 60),
                         Schedule(days: everyDay, start: 0, end: 24 * 60)] {
            XCTAssertFalse(schedule.isValid, "\(schedule)")
            XCTAssertNil(schedule.window(at: at(0, 30), calendar: calendar), "\(schedule)")
        }
        XCTAssertTrue(night.isValid)
    }

    /// 8 March 2026: New York skips from 2:00 to 3:00.
    func testASkippedTimeMovesForward() {
        let start = Schedule(days: [1], start: 2 * 60 + 30, end: 4 * 60)
        XCTAssertEqual(start.window(at: at(3, 0, day: 8, month: 3), calendar: calendar),
                       DateInterval(start: at(3, 0, day: 8, month: 3), end: at(4, 0, day: 8, month: 3)))
        let end = Schedule(days: [1], start: 60, end: 2 * 60 + 30)
        XCTAssertEqual(end.window(at: at(1, 30, day: 8, month: 3), calendar: calendar)?.end, at(3, 0, day: 8, month: 3))
        // All of it in the skipped hour: nothing left of it that night, and it's back the next week.
        let gone = Schedule(days: [1], start: 2 * 60, end: 2 * 60 + 30)
        for minute in [0, 30, 59] {
            XCTAssertNil(gone.window(at: at(1, minute, day: 8, month: 3), calendar: calendar))
            XCTAssertNil(gone.window(at: at(3, minute, day: 8, month: 3), calendar: calendar))
        }
        XCTAssertNotNil(gone.window(at: at(2, 15, day: 15, month: 3), calendar: calendar))
    }

    /// 1 November 2026: New York has 1:00 to 2:00 twice.
    func testARepeatedTimeTakesTheFirst() throws {
        let schedule = Schedule(days: [1], start: 60, end: 60 + 30)
        let first = at(1, 0, day: 1, month: 11)
        let window = try XCTUnwrap(schedule.window(at: first, calendar: calendar))
        XCTAssertEqual(window, DateInterval(start: first, duration: 30 * 60))
        XCTAssertNil(schedule.window(at: first.addingTimeInterval(3600), calendar: calendar), "1:00 the second time")
        // A night over it is an hour longer.
        let long = Schedule(days: [7], start: 23 * 60, end: 6 * 60)
        XCTAssertEqual(long.window(at: at(3, 0, day: 1, month: 11), calendar: calendar)?.duration, 8 * 3600)
    }

    /// 8 March 2026: Havana skips from midnight to 1:00, so that day starts at 1:00.
    func testADayThatStartsAtOne() {
        calendar = Self.calendar("America/Havana")
        let early = Schedule(days: [1], start: 0, end: 2 * 60)
        XCTAssertEqual(early.window(at: at(1, 30, day: 8, month: 3), calendar: calendar),
                       DateInterval(start: at(1, 0, day: 8, month: 3), end: at(2, 0, day: 8, month: 3)))
        let saturdayNight = Schedule(days: [7], start: 22 * 60, end: 7 * 60)
        XCTAssertEqual(saturdayNight.window(at: at(3, 0, day: 8, month: 3), calendar: calendar),
                       DateInterval(start: at(22, 0, day: 7, month: 3), end: at(7, 0, day: 8, month: 3)))
        let midnight = Schedule(days: [1], start: 20 * 60, end: 21 * 60)
        XCTAssertNotNil(midnight.window(at: at(20, 30, day: 8, month: 3), calendar: calendar))
    }

    // MARK: Words

    func testItsSummarySaysTheTimesAndTheDaysInTheRegionsOrder() {
        func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }
        var region = calendar
        region.firstWeekday = 1
        XCTAssertEqual(plain(night.summary(calendar: region, locale: locale)), "10:00 PM–7:00 AM, every day")
        XCTAssertEqual(plain(Schedule(days: [1, 2, 4], start: 9 * 60, end: 17 * 60).summary(calendar: region, locale: locale)),
                       "9:00 AM–5:00 PM, Sun, Mon, Wed")
        region.firstWeekday = 2
        XCTAssertEqual(plain(Schedule(days: [1, 2, 4], start: 9 * 60, end: 17 * 60).summary(calendar: region, locale: locale)),
                       "9:00 AM–5:00 PM, Mon, Wed, Sun")
        XCTAssertEqual(Schedule.weekOrder(region), [2, 3, 4, 5, 6, 7, 1])
        XCTAssertEqual(night.summary(calendar: region, locale: Locale(identifier: "en_GB")), "22:00–07:00, every day")
    }

    // MARK: Pausing and resuming by it

    func testItPausesWhenTheWindowStartsAndResumesWhenItEnds() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        XCTAssertNil(pause(of: ipad), "not yet")
        pass(to: at(21, 59))
        XCTAssertNil(pause(of: ipad))
        pass(to: at(22, 0))
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd))
        XCTAssertEqual(sent(ipad), .until(tonightEnd), "sent to Go paused")
        XCTAssertEqual(saved(ipad)?.paused, .until(tonightEnd))
        XCTAssertEqual(saved(ipad)?.applied, WireGuardSetup.Applied(end: tonightEnd, owns: true))
        XCTAssertFalse(session.wireGuardConnected.contains(ipad.address))
        pass(to: at(6, 59, day: 11))
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd))
        pass(to: tonightEnd)
        XCTAssertNil(pause(of: ipad))
        XCTAssertNil(sent(ipad))
        XCTAssertNil(saved(ipad)?.applied)
        pass(to: at(22, 0, day: 11))
        XCTAssertEqual(pause(of: ipad), .until(at(7, 0, day: 12)), "and again the next night")
    }

    func testTheWatcherRoundAppliesItOffScreen() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        session.leftScreen()
        now = at(22, 0)
        session.watch()
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd))
        XCTAssertEqual(sent(ipad), .until(tonightEnd))
    }

    func testAResumeByYouHoldsUntilTheNextWindow() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(22, 0))
        session.resumeWireGuardDevice(ipad.id)
        XCTAssertEqual(saved(ipad)?.applied?.owns, false)
        pass(to: at(23, 0))
        XCTAssertNil(pause(of: ipad))
        makeSession()
        XCTAssertNil(sent(ipad), "after a relaunch too")
        pass(to: at(2, 0, day: 11))
        XCTAssertNil(pause(of: ipad))
        pass(to: at(22, 0, day: 11))
        XCTAssertEqual(pause(of: ipad), .until(at(7, 0, day: 12)))
    }

    func testAShortcutsResumeHoldsToo() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(22, 0))
        _ = session.shortcutResume(ipad.id, named: "iPad")
        pass(to: at(23, 0))
        XCTAssertNil(pause(of: ipad))
    }

    func testAPauseByYouOrAtTheLimitIsLeftAlone() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        session.pauseWireGuardDevice(ipad.id)
        pass(to: at(22, 0))
        XCTAssertEqual(pause(of: ipad), .byYou)
        pass(to: tonightEnd)
        XCTAssertEqual(pause(of: ipad), .byYou)

        let other = try iPad()
        XCTAssertTrue(session.setSchedule(other.id, night))
        XCTAssertTrue(session.setLimit(other.id, 1_000))
        server.peerTraffic = [other.address: TrafficTotals(bytesUp: 0, bytesDown: 2_000)]
        pass(to: at(15, 16))
        XCTAssertEqual(pause(of: other), .atLimit)
        pass(to: at(22, 0))
        XCTAssertEqual(pause(of: other), .atLimit)
        pass(to: tonightEnd)
        XCTAssertEqual(pause(of: other), .atLimit)
    }

    func testAShorterPauseChosenInsideTheWindowLeavesItRunning() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(22, 0))
        _ = session.shortcutPause(ipad.id, named: "iPad", for: .halfHour)
        XCTAssertEqual(pause(of: ipad), .until(at(22, 30)))
        pass(to: at(22, 30))
        XCTAssertNil(pause(of: ipad))
        pass(to: at(23, 0))
        XCTAssertNil(pause(of: ipad))
    }

    func testAShortcutsPauseThatOutlastsTheWindowIsKept() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(22, 0))
        _ = session.shortcutPause(ipad.id, named: "iPad", for: .untilResumed)
        pass(to: tonightEnd)
        XCTAssertEqual(pause(of: ipad), .byYou)
    }

    func testAShorterTimedPauseIsExtendedAndComesBackWhenTheScheduleGoes() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        now = at(21, 50)
        session.pauseWireGuardDevice(ipad.id, for: .hour)
        pass(to: at(22, 0))
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd))
        XCTAssertEqual(saved(ipad)?.applied, WireGuardSetup.Applied(end: tonightEnd, owns: true, manual: at(22, 50)))
        now = at(22, 10)
        XCTAssertTrue(session.setSchedule(ipad.id, nil))
        XCTAssertEqual(pause(of: ipad), .until(at(22, 50)), "the rest of the hour you chose")
        XCTAssertNil(saved(ipad)?.applied)

        // Once that hour is over, nothing is left of it.
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        now = at(22, 55)
        session.sampleTraffic()
        XCTAssertTrue(session.setSchedule(ipad.id, nil))
        XCTAssertNil(pause(of: ipad))
    }

    /// Paused for an hour at 3:15 PM, until 4:15: a window ending then, or before, leaves it yours.
    func testATimedPauseEndingWithTheWindowOrLaterIsYourOwn() throws {
        for end in [15, 10] {
            let ipad = try iPad()
            XCTAssertTrue(session.setSchedule(ipad.id, Schedule(days: everyDay, start: 16 * 60, end: 16 * 60 + end)))
            session.pauseWireGuardDevice(ipad.id, for: .hour)
            pass(to: at(16, 0))
            XCTAssertEqual(saved(ipad)?.applied?.owns, false)
            XCTAssertTrue(session.setSchedule(ipad.id, nil))
            XCTAssertEqual(pause(of: ipad), .until(at(16, 15)), "not the schedule's to lift")
            pass(to: at(16, 15))
            XCTAssertNil(pause(of: ipad))
        }
    }

    // MARK: Changing it

    func testAChangeInsideTheWindowAppliesAtOnceInOneSave() throws {
        let ipad = try iPad()
        now = at(23, 0)
        var saves = secrets.saves
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        XCTAssertEqual(secrets.saves, saves + 1)
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd))
        XCTAssertEqual(sent(ipad), .until(tonightEnd))

        saves = secrets.saves
        XCTAssertTrue(session.setSchedule(ipad.id, Schedule(days: everyDay, start: 22 * 60, end: 8 * 60)))
        XCTAssertEqual(secrets.saves, saves + 1)
        XCTAssertEqual(pause(of: ipad), .until(at(8, 0, day: 11)), "a new end")

        XCTAssertTrue(session.setSchedule(ipad.id, Schedule(days: everyDay, start: 9 * 60, end: 17 * 60)))
        XCTAssertNil(pause(of: ipad), "no window now")
        XCTAssertNil(sent(ipad))
        XCTAssertNil(saved(ipad)?.applied)
        XCTAssertEqual(saved(ipad)?.schedule?.start, 9 * 60)
    }

    func testAResumeHoldsThroughAChangeThatKeepsTheEnd() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(23, 0))
        session.resumeWireGuardDevice(ipad.id)
        XCTAssertTrue(session.setSchedule(ipad.id, Schedule(days: everyDay, start: 21 * 60, end: 7 * 60)))
        XCTAssertNil(pause(of: ipad))
    }

    func testALimitLiftedInsideTheWindowLeavesItPausedByTheSchedule() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        XCTAssertTrue(session.setLimit(ipad.id, 1_000))
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 2_000)]
        pass(to: at(15, 16))
        pass(to: at(22, 0))
        XCTAssertEqual(pause(of: ipad), .atLimit)
        let before = server.setups.count
        XCTAssertTrue(session.setLimit(ipad.id, nil))
        session.sampleTraffic()
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd))
        XCTAssertTrue(server.setups.dropFirst(before).allSatisfy { sent(ipad, in: $0) != nil }, "never let through")
        pass(to: tonightEnd)
        XCTAssertNil(pause(of: ipad))
    }

    func testAResumeAtTheLimitInsideTheWindowHoldsOnceTheLimitLifts() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        XCTAssertTrue(session.setLimit(ipad.id, 1_000))
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 2_000)]
        pass(to: at(15, 16))
        pass(to: at(22, 0))
        session.resumeWireGuardDevice(ipad.id)
        XCTAssertTrue(session.setLimit(ipad.id, nil))
        session.sampleTraffic()
        XCTAssertNil(pause(of: ipad))
    }

    func testRemovingItOverTheLimitGoesStraightToTheLimit() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(22, 0))
        XCTAssertTrue(session.setLimit(ipad.id, 1_000))
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 2_000)]
        session.sampleTraffic()
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd), "the scheduled pause holds over the limit")
        let before = server.setups.count
        XCTAssertTrue(session.setSchedule(ipad.id, nil))
        XCTAssertEqual(pause(of: ipad), .atLimit)
        XCTAssertTrue(server.setups.dropFirst(before).allSatisfy { sent(ipad, in: $0) != nil }, "never let through")
    }

    func testTheWindowTheLimitAndAnExpiredPauseInOneRound() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        XCTAssertTrue(session.setLimit(ipad.id, 1_000))
        now = at(21, 30)
        session.pauseWireGuardDevice(ipad.id, for: .halfHour)
        let before = server.setups.count
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 2_000)]
        pass(to: at(22, 0))
        XCTAssertEqual(pause(of: ipad), .atLimit)
        XCTAssertTrue(server.setups.dropFirst(before).allSatisfy { sent(ipad, in: $0) != nil }, "never let through")
        XCTAssertEqual(session.limitAlerts.last?.kind, .reached, "told now, not when the window ends")
    }

    func testTheTimeZoneChanging() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(22, 0))
        calendar = Self.calendar("America/Chicago") // an hour behind: 9 PM there
        makeSession()
        session.sampleTraffic()
        XCTAssertNil(pause(of: ipad))
        pass(to: at(22, 0))
        XCTAssertEqual(pause(of: ipad), .until(at(7, 0, day: 11)), "7:00 there")
    }

    // MARK: Saving

    func testAPauseThatCantBeSavedIsTriedAgain() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        secrets.savesFail = true
        pass(to: at(22, 0))
        XCTAssertNil(pause(of: ipad))
        XCTAssertNil(saved(ipad)?.applied)
        secrets.savesFail = false
        pass(to: at(22, 0).addingTimeInterval(1))
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd))
    }

    func testAWindowStartingWhileItCantBeSavedStillKeepsItOut() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        secrets.savesFail = true
        pass(to: at(22, 0))
        XCTAssertEqual(sent(ipad), .until(tonightEnd))
    }

    func testAHoldThatWasNeverSavedEndsWithItsWindow() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        secrets.savesFail = true
        pass(to: at(22, 0))
        XCTAssertNotNil(sent(ipad))
        pass(to: tonightEnd)
        XCTAssertNil(sent(ipad))
    }

    func testAResumeBeforeTheWindowsFirstReadHolds() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        session.pauseWireGuardDevice(ipad.id)
        now = at(22, 0) // the window has started, nothing has been read since
        session.resumeWireGuardDevice(ipad.id)
        pass(to: at(22, 1))
        XCTAssertNil(pause(of: ipad))
        XCTAssertNil(sent(ipad))
    }

    func testPausingOneDeviceAsAnothersWindowEndsDoesntLetThatOneThrough() throws {
        let ipad = try iPad()
        let other = try XCTUnwrap(devices.connectReady())
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(22, 0))
        XCTAssertTrue(session.setLimit(ipad.id, 1_000))
        server.peerTraffic = [ipad.address: TrafficTotals(bytesUp: 0, bytesDown: 2_000)]
        session.sampleTraffic()
        now = tonightEnd // the window is over, nothing has been read since
        let before = server.setups.count
        session.pauseWireGuardDevice(other.id)
        XCTAssertTrue(server.setups.dropFirst(before).allSatisfy { sent(ipad, in: $0) != nil }, "never let through")
        pass(to: tonightEnd)
        XCTAssertEqual(pause(of: ipad), .atLimit)
    }

    func testAScheduleThatCantBeSavedChangesNothing() throws {
        let ipad = try iPad()
        now = at(23, 0)
        secrets.savesFail = true
        XCTAssertFalse(session.setSchedule(ipad.id, night))
        XCTAssertNil(session.wireGuardPeers.first?.schedule)
        XCTAssertNil(pause(of: ipad))
        XCTAssertEqual(session.wireGuardDeviceProblem?.text, "The schedule couldn't be saved.")
        secrets.savesFail = false
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        XCTAssertNil(session.wireGuardDeviceProblem)
    }

    func testAfterARelaunchInsideAWindowTheFirstStartKeepsItPaused() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        now = at(23, 0) // Tether wasn't running when the window started
        makeSession()
        XCTAssertEqual(sent(ipad, in: server.setups.first), .until(tonightEnd))
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd), "and saved at once")
    }

    func testTheFirstStartKeepsItPausedAlsoWhenThePauseCantBeSaved() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        now = at(23, 0)
        secrets.savesFail = true
        makeSession()
        XCTAssertFalse(server.setups.isEmpty)
        XCTAssertTrue(server.setups.allSatisfy { sent(ipad, in: $0) == .until(tonightEnd) })
        secrets.savesFail = false
        session.watch()
        XCTAssertEqual(saved(ipad)?.paused, .until(tonightEnd))
    }

    func testAnOverSchedulePauseResumesAfterARelaunch() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(22, 0))
        now = at(8, 0, day: 11)
        makeSession()
        session.sampleTraffic()
        XCTAssertNil(pause(of: ipad))
    }

    // MARK: The proxy

    func testTheProxyFollowsItsScheduleAndTurningItOnAgainDoesntDefeatIt() throws {
        _ = try iPad()
        XCTAssertTrue(session.setProxy(on: true))
        let id = try XCTUnwrap(session.proxy?.id)
        XCTAssertTrue(session.setSchedule(id, night))
        pass(to: at(22, 0))
        XCTAssertEqual(session.proxy?.paused, .until(tonightEnd))
        XCTAssertEqual(server.lastSetup?.proxy?.paused, .until(tonightEnd))
        XCTAssertTrue(session.setProxy(on: false))
        let before = server.setups.count
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertEqual(session.proxy?.paused, .until(tonightEnd))
        XCTAssertTrue(server.setups.dropFirst(before).allSatisfy { $0.proxy?.paused != nil }, "never let through")
        // Already on, Resume is a resume: Add a device's button, say.
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertNil(session.proxy?.paused)
        pass(to: at(23, 0))
        XCTAssertNil(session.proxy?.paused)
        // Off and on after that: turned on anew, inside the window.
        XCTAssertTrue(session.setProxy(on: false))
        XCTAssertTrue(session.setProxy(on: true))
        XCTAssertEqual(session.proxy?.paused, .until(tonightEnd))
        pass(to: tonightEnd)
        XCTAssertNil(session.proxy?.paused)
    }

    // MARK: A new config, and a backup

    func testANewConfigTakesTheScheduleAndTheResumeWithIt() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(22, 0))
        session.resumeWireGuardDevice(ipad.id)
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        server.connected = [ready.address]
        session.sampleTraffic()
        let new = try XCTUnwrap(session.wireGuardPeers.first { $0.id == ipad.id })
        XCTAssertNotEqual(new.publicKey, ipad.publicKey)
        XCTAssertEqual(new.schedule, night)
        XCTAssertNil(new.paused)
        pass(to: at(23, 0))
        XCTAssertNil(pause(of: ipad), "the resume holds for the new config")
        XCTAssertNil(session.wireGuardReady?.peer.schedule, "the code for the next device has none")
    }

    func testANewConfigForAPausedDeviceStaysPausedByItsSchedule() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setSchedule(ipad.id, night))
        pass(to: at(22, 0))
        session.openAddWindow(replacing: ipad.id)
        let ready = try XCTUnwrap(session.wireGuardReady)
        XCTAssertEqual(server.lastSetup?.ready?.paused, .until(tonightEnd))
        server.connected = [ready.address]
        session.sampleTraffic()
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd))
        pass(to: tonightEnd)
        XCTAssertNil(pause(of: ipad))
    }

    func testItSurvivesARoundTripAndOlderSetupsHaveNone() throws {
        var setup = WireGuardSetup.new()
        let peer = try XCTUnwrap(setup.addPeer(name: "iPad"))
        setup.turnProxy(on: true)
        setup.setSchedule(peer.id, night)
        setup.setSchedule(try XCTUnwrap(setup.proxy?.id), night)
        setup.peers[0].applied = WireGuardSetup.Applied(end: tonightEnd, owns: true, manual: at(23, 0))
        setup.proxy?.applied = WireGuardSetup.Applied(end: tonightEnd, owns: false)
        XCTAssertEqual(try JSONDecoder().decode(WireGuardSetup.self, from: JSONEncoder().encode(setup)), setup)

        var older = WireGuardSetup.new()
        _ = older.addPeer(name: "iPad")
        older.turnProxy(on: true)
        let data = try JSONEncoder().encode(older)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("schedule"))
        let read = try JSONDecoder().decode(WireGuardSetup.self, from: data)
        XCTAssertNil(read.peers[0].schedule)
        XCTAssertNil(read.proxy?.applied)
    }

    /// Whatever a newer version saves there, the setup stays readable, as for a pause.
    func testAScheduleThisVersionCantReadIsNone() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(setup)) as? [String: Any])
        var peers = try XCTUnwrap(json["peers"] as? [[String: Any]])
        peers[0]["schedule"] = ["rules": "sunset"]
        peers[0]["applied"] = "yes"
        json["peers"] = peers
        let read = try JSONDecoder().decode(WireGuardSetup.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(read.peers.count, 1)
        XCTAssertNil(read.peers[0].schedule?.window(at: at(23, 0), calendar: calendar))
        XCTAssertEqual(read.peers[0].applied?.owns ?? false, false)
    }

    private func backup(of setup: WireGuardSetup, made: Date) -> TetherBackup {
        TetherBackup(setup: setup, settings: nil, made: made, app: "1.18.0 (900)")
    }

    func testAScheduleMissingATimeIsNoneRatherThanMidnight() throws {
        for saved in [#"{"days":[1,2,3],"end":420}"#, #"{"days":[1,2,3],"start":1320}"#, #"{"days":[1,2,3],"start":"22:00","end":420}"#] {
            let read = try JSONDecoder().decode(Schedule.self, from: Data(saved.utf8))
            XCTAssertNil(read.window(at: at(23, 0), calendar: calendar), saved)
            XCTAssertNil(read.window(at: at(0, 30), calendar: calendar), saved)
            XCTAssertTrue(read.days.isEmpty, "a backup keeps none: \(saved)")
        }
    }

    func testABackupCarriesTheScheduleButNotWhatItApplied() throws {
        var setup = WireGuardSetup.new()
        let ipad = try XCTUnwrap(setup.addPeer(name: "iPad"))
        let mac = try XCTUnwrap(setup.addPeer(name: "Mac"))
        setup.turnProxy(on: true)
        let proxy = try XCTUnwrap(setup.proxy?.id)
        for id in [ipad.id, mac.id, proxy] {
            setup.setSchedule(id, night)
            setup.pausePeer(id, .until(tonightEnd))
        }
        setup.peers[0].applied = WireGuardSetup.Applied(end: tonightEnd, owns: true)
        setup.peers[1].applied = WireGuardSetup.Applied(end: tonightEnd, owns: true, manual: at(23, 30))
        setup.proxy?.applied = WireGuardSetup.Applied(end: tonightEnd, owns: false)
        let restored = try backup(of: setup, made: at(23, 0)).setup()
        XCTAssertEqual(restored.peers.map(\.schedule), [night, night])
        XCTAssertEqual(restored.peers.map(\.applied), [nil, nil])
        XCTAssertNil(restored.peers[0].paused, "the schedule's own pause stays behind")
        XCTAssertEqual(restored.peers[1].paused, .until(at(23, 30)), "yours, that it extended")
        XCTAssertEqual(restored.proxy?.schedule, night)
        XCTAssertEqual(restored.proxy?.paused, .until(tonightEnd), "yours")
    }

    func testRestoreRefusesAScheduleThatMakesNoSense() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        setup.turnProxy(on: true)
        for bad in [Schedule(days: [0], start: 0, end: 60), Schedule(days: [2], start: 60, end: 60),
                    Schedule(days: [2], start: 0, end: 1_440)] {
            var file = backup(of: setup, made: at(23, 0))
            file.devices[0].schedule = bad
            XCTAssertThrowsError(try file.setup(), "\(bad)")
            file.devices[0].schedule = nil
            file.proxy?.schedule = bad
            XCTAssertThrowsError(try file.setup(), "\(bad)")
        }
        var file = backup(of: setup, made: at(23, 0))
        file.devices[0].schedule = Schedule(days: [], start: 0, end: 60)
        XCTAssertNil(try file.setup().peers[0].schedule, "no days is no schedule")
    }

    func testARestoreOverAnExistingProxyTakesTheBackupsSchedule() throws {
        let ipad = try iPad()
        XCTAssertTrue(session.setProxy(on: true))
        var other = devices.setup
        other.setSchedule(ipad.id, night)
        other.setSchedule(try XCTUnwrap(other.proxy?.id), night)
        now = at(23, 0)
        let restored = try backup(of: other, made: now).setup()
        let before = server.setups.count
        XCTAssertTrue(session.restoreWireGuard(restored))
        XCTAssertEqual(session.proxy?.schedule, night)
        XCTAssertEqual(session.proxy?.paused, .until(tonightEnd))
        XCTAssertEqual(pause(of: ipad), .until(tonightEnd))
        let starts = server.setups.dropFirst(before)
        XCTAssertFalse(starts.isEmpty)
        XCTAssertTrue(starts.allSatisfy { sent(ipad, in: $0) != nil && $0.proxy?.paused != nil }, "never let through")

        // A backup without a proxy leaves this one, its schedule with it.
        var none = restored
        none.proxy = nil
        XCTAssertTrue(session.restoreWireGuard(none))
        XCTAssertEqual(session.proxy?.schedule, night)
        XCTAssertEqual(session.proxy?.on, false)
    }
}

import XCTest
@testable import TetherCore

/// What the status card at the top of Home says (H1, M9), the waiting hint (H2), and the warnings
/// and notes under it (M13).
final class HomeStatusTests: XCTestCase {
    private func status(localNetworkDenied: Bool = false, problem: WireGuardProblem? = nil, sharing: Bool = false,
                        blocked: Bool = false, onlyFamily: Interfaces.Family? = nil) -> HomeStatus {
        HomeStatus(localNetworkDenied: localNetworkDenied, problem: problem, sharing: sharing, blockedWithoutVPN: blocked, onlyFamily: onlyFamily)
    }

    private let explanation = "Joining the hotspot alone doesn't use Tether. Connect with WireGuard or set up the proxy."

    /// Sharing as Home sees it, with who uses it: a device connected unless said otherwise.
    private func using(devices: Int = 0, proxy: Bool = false, paused: Int = 0, added: Bool = false, wiFi: Bool = false,
                       sharing: Bool = true, blocked: Bool = false, problem: WireGuardProblem? = nil, denied: Bool = false,
                       until: String? = nil) -> HomeStatus {
        HomeStatus(localNetworkDenied: denied, problem: problem, sharing: sharing, blockedWithoutVPN: blocked, onlyFamily: nil,
                   totalBlockedUntil: until, using: UsingTether(devices: devices, proxy: proxy, paused: paused, added: added, wiFi: wiFi))
    }

    /// Sharing only while something uses it: a connected device or the proxy. Otherwise ready.
    func testReadyWhileNoDeviceUsesIt() {
        XCTAssertEqual(using(), .ready(UsingTether()))
        XCTAssertEqual(using(devices: 1, added: true), .sharing)
        XCTAssertEqual(using(proxy: true, added: true), .sharing)
        XCTAssertEqual(using(devices: 2, proxy: true, added: true), .sharing)
        // The first device connects, and leaves again.
        let ready = using(added: true)
        XCTAssertNotEqual(ready, using(devices: 1, added: true))
        XCTAssertEqual(ready, using(added: true))
    }

    /// Everything that comes before Sharing comes before ready too.
    func testReadyComesAfterWhatKeepsDevicesOut() {
        XCTAssertEqual(using(denied: true), .localNetworkOff)
        XCTAssertEqual(using(problem: .keysLocked), .problem(.keysLocked))
        XCTAssertEqual(using(until: "December 1"), .totalReached(resets: "December 1", vpnLine: nil))
        XCTAssertEqual(using(blocked: true), .keptOut(onlyFamily: nil))
        XCTAssertEqual(using(sharing: false), .waiting)
    }

    /// The live dot and the speeds only while something uses Tether. The carrier's card and its
    /// measuring while it's ready too, as while sharing.
    func testTheLiveDotAndTheCarrier() {
        XCTAssertTrue(using(devices: 1).live)
        XCTAssertFalse(using().live)
        XCTAssertTrue(using().showsCarrier)
        XCTAssertTrue(using(devices: 1).showsCarrier)
        for state in [using(sharing: false), using(blocked: true), using(until: "December 1"), using(denied: true), using(problem: .keysLocked)] {
            XCTAssertFalse(state.showsCarrier, "\(state)")
        }
    }

    /// "Yet" only with nothing added. A paused device says so. Over Wi-Fi it says that, not the hotspot.
    func testWhatReadySays() {
        let cases: [(HomeStatus, String, String, UInt)] = [
            (using(), "No device is using Tether yet", explanation, #line),
            (using(added: true), "No device connected", explanation, #line),
            (using(paused: 1, added: true), "No device connected", "1 device paused", #line),
            (using(paused: 2, added: true), "No device connected", "2 devices paused", #line),
            (using(wiFi: true), "No device connected", "Over Wi-Fi", #line),
            (using(added: true, wiFi: true), "No device connected", "Over Wi-Fi", #line),
            (using(paused: 1, added: true, wiFi: true), "No device connected", "Over Wi-Fi · 1 device paused", #line),
        ]
        for (state, title, line, at) in cases {
            XCTAssertEqual(state.title, title, line: at)
            XCTAssertEqual(state.line, line, line: at)
            XCTAssertNil(state.body, line: at)
            XCTAssertFalse(state.live, line: at)
        }
    }

    /// Local Network first, then WireGuard's problem, hotspot or not, then the VPN rule, sharing, waiting.
    func testOneStateInOrder() {
        XCTAssertEqual(status(localNetworkDenied: true, problem: .keysLocked, sharing: true, blocked: true), .localNetworkOff)
        XCTAssertEqual(status(problem: .keysLocked), .problem(.keysLocked), "with the hotspot off too")
        XCTAssertEqual(status(sharing: true, blocked: true, onlyFamily: .ipv4), .keptOut(onlyFamily: .ipv4))
        XCTAssertEqual(status(sharing: true), .sharing)
        XCTAssertEqual(status(blocked: true), .waiting, "the VPN rule keeps nobody out without the hotspot")
        XCTAssertEqual(status(), .waiting)
    }

    func testWhatEachStateSays() {
        let cases: [(HomeStatus, String, String?, String?, Bool, UInt)] = [
            (.localNetworkOff, "Devices can't connect", "Local Network is off for Tether", nil, false, #line),
            (.problem(.portTaken), "Port 51820 is taken", WireGuardProblem.portTaken.line, nil, false, #line),
            (.keptOut(onlyFamily: nil), "Devices kept out", "No VPN is on",
             "No device gets through until a VPN is on. Turn your VPN on, or turn off Only share through a VPN in Settings.", false, #line),
            (.keptOut(onlyFamily: .ipv4), "Devices kept out", "Your VPN carries only IPv4",
             "This iPhone's IPv6 goes around it, so no device gets through. Turn on IPv6 in your VPN, or turn off Only share through a VPN in Settings.", false, #line),
            (.sharing, "Sharing", nil, nil, true, #line),
            (.waiting, "Waiting for a device on the hotspot", nil, nil, false, #line),
        ]
        for (state, title, line, body, live, at) in cases {
            XCTAssertEqual(state.title, title, line: at)
            XCTAssertEqual(state.line, line, line: at)
            XCTAssertEqual(state.body, body, line: at)
            XCTAssertEqual(state.live, live, line: at)
        }
    }

    /// The number is the keep-alive's wait, as Start Tether's reply says it (H2).
    func testTheSleepHintFollowsTheKeepAlivesWait() {
        XCTAssertEqual(KeepAlivePolicy.grace, 600)
        XCTAssertEqual(WakeHelp.minutes, Int(KeepAlivePolicy.grace / 60))
        XCTAssertEqual(HomeStatus.sleepHint,
                       "Open Tether before you turn the hotspot on. It waits 10 minutes after you leave it, then sleeps. To wake it without opening it, see Settings > Help.")
        XCTAssertEqual(WakeHelp.title, "Start without opening Tether")
        XCTAssertEqual(WakeHelp.lines.last, "Each one wakes Tether for 10 minutes, the same as opening it.")
        XCTAssertEqual(WakeHelp.lines.count, 4)
    }

    // MARK: Warnings and notes (M13)

    private let stop = LastStop(at: Date(timeIntervalSince1970: 1_800_000_000), reason: .byYou)

    /// Expiry, stale config, low battery, the total limit, then the notes, whatever order they come in.
    func testWarningsComeInOneOrder() {
        let guest = HomeNote.guestEnded(WireGuardSetup.GuestNote(name: "iPad", count: 1, at: stop.at))
        let all: [HomeNote] = [.statsOn, .offerNotifications, .stopIgnored, guest, .lastStop(stop), .totalNear("t"), .lowBattery("b"), .staleConfig, .expiry("x")]
        XCTAssertEqual(HomeNote.fold(all, expanded: true).shown,
                       [.expiry("x"), .staleConfig, .lowBattery("b"), .totalNear("t"), .lastStop(stop), guest, .stopIgnored, .offerNotifications, .statsOn])
        XCTAssertEqual(all.filter(\.isNote), [.statsOn, .offerNotifications, .stopIgnored, guest, .lastStop(stop)],
                       "only what can be dismissed: the total limit's lines stay")
        XCTAssertFalse(HomeNote.totalLifted("l").isNote)
    }

    /// Warnings never fold, however many there are.
    func testWarningsNeverFold() {
        let three = HomeNote.fold([.lowBattery("b"), .expiry("x"), .staleConfig], expanded: false)
        XCTAssertEqual(three.shown, [.expiry("x"), .staleConfig, .lowBattery("b")])
        XCTAssertNil(three.more)
        let four = HomeNote.fold([.lowBattery("b"), .expiry("x"), .staleConfig, .totalLifted("l"), .stopIgnored], expanded: false)
        XCTAssertEqual(four.shown.count, 5, "four warnings and one note")
        XCTAssertNil(four.more)
    }

    /// One or two notes all show. Three or more show the first, and the rest behind a link that counts
    /// them, until it's tapped.
    func testThreeOrMoreNotesFold() {
        XCTAssertEqual(HomeNote.fold([], expanded: false).shown, [])
        let two = HomeNote.fold([.expiry("x"), .lowBattery("b"), .stopIgnored, .statsOn], expanded: false)
        XCTAssertEqual(two.shown, [.expiry("x"), .lowBattery("b"), .stopIgnored, .statsOn])
        XCTAssertNil(two.more)
        let three = HomeNote.fold([.statsOn, .expiry("x"), .stopIgnored, .lowBattery("b"), .offerNotifications], expanded: false)
        XCTAssertEqual(three.shown, [.expiry("x"), .lowBattery("b"), .stopIgnored])
        XCTAssertEqual(three.more, "2 more notes")
        let four = HomeNote.fold([.statsOn, .offerNotifications, .stopIgnored, .lastStop(stop)], expanded: false)
        XCTAssertEqual(four.shown, [.lastStop(stop)])
        XCTAssertEqual(four.more, "3 more notes")
        let open = HomeNote.fold([.statsOn, .offerNotifications, .stopIgnored, .lastStop(stop)], expanded: true)
        XCTAssertEqual(open.shown.count, 4)
        XCTAssertNil(open.more)
    }

    /// The stats note is the last: folded, it isn't made, so it isn't counted as seen (#431).
    func testAFoldedStatsNoteIsNotShown() {
        let folded = HomeNote.fold([.statsOn, .offerNotifications, .stopIgnored], expanded: false)
        XCTAssertFalse(folded.shown.contains(.statsOn))
    }

    func testWhatEachNoteSays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = stop.at.addingTimeInterval(60)
        func text(_ note: HomeNote) -> String { note.text(now: now, calendar: calendar, locale: Locale(identifier: "en_US")) }
        XCTAssertEqual(text(.lowBattery("Battery at 18%.")), "Battery at 18%.")
        XCTAssertEqual(text(.expiry("Tether stops opening today.")), "Tether stops opening today.")
        XCTAssertEqual(text(.staleConfig),
                       "A device is trying to connect with a config that no longer works. Delete its tunnel in WireGuard, then add the device again.")
        XCTAssertEqual(text(.lastStop(stop)), stop.text(now: now, calendar: calendar, locale: Locale(identifier: "en_US")))
        XCTAssertEqual(text(.stopIgnored), "Stop does nothing while Tether is open. To stop, turn off Personal Hotspot.")
        XCTAssertEqual(text(.offerNotifications), "Tether can tell you when a device connects or sharing stops.")
        XCTAssertEqual(text(.statsOn), "Tether sends anonymous stats, like crashes, how sharing went and a daily “Tether ran” row, to get more stable. Never addresses, sites or device names.")
    }

    /// A guest's end (#525): its name and when, or how many ended together.
    func testWhatAnEndedGuestsNoteSays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let ended = calendar.date(from: DateComponents(year: 2026, month: 10, day: 17, hour: 19))!
        func text(_ name: String?, _ count: Int, after seconds: TimeInterval) -> String {
            HomeNote.guestEnded(WireGuardSetup.GuestNote(name: name, count: count, at: ended))
                .text(now: ended.addingTimeInterval(seconds), calendar: calendar, locale: Locale(identifier: "en_US"))
                .replacingOccurrences(of: "\u{202F}", with: " ")
        }
        XCTAssertEqual(text("iPad", 1, after: 60), "iPad's guest time ended today at 7:00 PM. It was removed.")
        XCTAssertEqual(text("iPad", 1, after: 24 * 3600), "iPad's guest time ended yesterday at 7:00 PM. It was removed.")
        XCTAssertEqual(text("iPad", 1, after: 72 * 3600), "iPad's guest time ended on October 17 at 7:00 PM. It was removed.")
        XCTAssertEqual(text(nil, 3, after: 60), "The guest time ended for 3 devices. They were removed.")
        XCTAssertEqual(HomeNote.guestEnded(WireGuardSetup.GuestNote(name: nil, count: 2, at: ended)).id, "note.guestEnded")
    }

    /// The warnings keep the identifiers the UI tests know them by.
    func testTheWarningsKeepTheirIdentifiers() {
        XCTAssertEqual(HomeNote.lowBattery("").id, "battery.low")
        XCTAssertEqual(HomeNote.staleConfig.id, "stale.warning")
        XCTAssertEqual(HomeNote.expiry("").id, "app.expiry")
        XCTAssertEqual(HomeNote.lastStop(stop).id, "note.lastStop")
        XCTAssertEqual(HomeNote.stopIgnored.id, "note.stopIgnored")
        XCTAssertEqual(HomeNote.offerNotifications.id, "note.notifications")
        XCTAssertEqual(HomeNote.statsOn.id, "note.stats")
    }
}

import XCTest
@testable import TetherCore

/// What the screens, the widgets and the restore say about the total limit (#512). What it does is in
/// TotalLimitTests.
final class TotalLimitWordsTests: XCTestCase {
    private let ipad = WireGuardSetup.Peer(name: "iPad", publicKey: Data(), address: "10.7.0.2")
    private let reached = "The total data limit is reached, so nothing gets through until December 1."
    private let also = "The total data limit also keeps it out until December 1."

    private func paused(_ pause: WireGuardSetup.Pause) -> WireGuardSetup.Peer {
        var peer = ipad
        peer.paused = pause
        return peer
    }

    // MARK: Home

    private func home(problem: WireGuardProblem? = nil, denied: Bool = false, sharing: Bool = true, noVPN: Bool = false,
                      until: String? = "December 1") -> HomeStatus {
        HomeStatus(localNetworkDenied: denied, problem: problem, sharing: sharing, blockedWithoutVPN: noVPN, onlyFamily: nil,
                   totalBlockedUntil: until)
    }

    func testHomeSaysTheTotalIsReachedAndUntilWhen() {
        let status = home()
        XCTAssertEqual(status, .totalReached(resets: "December 1", vpnLine: nil))
        XCTAssertEqual(status.title, "Total limit reached")
        XCTAssertEqual(status.line, "Nothing gets through until December 1.")
        XCTAssertNil(status.body)
        XCTAssertFalse(status.live)
        XCTAssertEqual(home(sharing: false), status, "also before a device joins")
        XCTAssertEqual(home(noVPN: true).body, VPNText.keptOutLine(onlyFamily: nil), "and the VPN is off too")
        XCTAssertEqual(home(until: nil), .sharing)
        XCTAssertEqual(home(denied: true), .localNetworkOff)
        XCTAssertEqual(home(problem: .keysLocked), .problem(.keysLocked))
        // Lifted with nothing connected yet: ready, not Sharing.
        let lifted = HomeStatus(localNetworkDenied: false, problem: nil, sharing: true, blockedWithoutVPN: false, onlyFamily: nil,
                                using: UsingTether(added: true))
        XCTAssertEqual(lifted.title, "No device connected")
    }

    func testTheLiftQuestion() {
        let question = LimitRules.LiftQuestion(resets: "December 1")
        XCTAssertEqual(question.title, "Lift the total limit?")
        XCTAssertEqual(question.message, "Everything gets through again until December 1. Devices with their own pause or limit stay paused.")
        XCTAssertEqual(LimitRules.LiftQuestion.confirm, "Lift the limit")
    }

    func testTheQuestionBeforeATotalThatBlocksAtOnce() {
        let question = LimitRules.TotalQuestion(used: 3_120_000_000, limit: 1_000_000_000, resets: "December 1")
        XCTAssertEqual(question.title, "Tether already used 3.12 GB")
        XCTAssertEqual(question.message, "With a 1 GB total limit nothing gets through now, until the count resets on December 1.")
        XCTAssertEqual(LimitRules.TotalQuestion.confirm, "Set the limit and block")
    }

    func testHomesQuietLineNearTheTotalAndLifted() {
        func note(limit: UInt64? = 10_000_000_000, used: UInt64, lifted: Bool = false, blocked: Bool = false) -> HomeNote? {
            HomeNote.total(limit: limit, used: used, lifted: lifted, blocked: blocked, period: .thisMonth, resets: "December 1")
        }
        XCTAssertNil(note(used: 8_999_999_999))
        let near = note(used: 9_000_000_000)
        XCTAssertEqual(near, .totalNear("Near the total limit: 9 GB of 10 GB this month."))
        XCTAssertEqual(near?.id, "total.near")
        XCTAssertEqual(near?.isNote, false, "it goes by itself")
        XCTAssertNil(note(limit: nil, used: 9_000_000_000))
        XCTAssertNil(note(used: 10_000_000_000, blocked: true), "the status card says it")
        let lifted = note(used: 12_000_000_000, lifted: true)
        XCTAssertEqual(lifted, .totalLifted("The total limit is lifted until December 1."))
        XCTAssertEqual(lifted?.id, "total.lifted")
        XCTAssertEqual(lifted?.isNote, false)
        XCTAssertEqual(lifted?.text(now: Date(), calendar: .current), "The total limit is lifted until December 1.")
    }

    /// After the warnings, before the notes.
    func testTheQuietLineKeepsItsPlace() {
        let fold = HomeNote.fold([.stopIgnored, .totalNear("n"), .staleConfig], expanded: true)
        XCTAssertEqual(fold.shown.map(\.id), ["stale.warning", "total.near", "note.stopIgnored"])
    }

    // MARK: A device and the proxy

    func testADeviceIsKeptOutByTheTotal() {
        let status = DeviceStatus(ipad, connected: [ipad.address], keptOut: false, totalBlocked: true)
        XCTAssertEqual(status, .totalBlocked)
        XCTAssertEqual(DeviceStatus(ipad, connected: [], keptOut: true, totalBlocked: true), .totalBlocked, "connected or not")
        XCTAssertEqual(status.label(), "Kept out, total limit")
        XCTAssertEqual(status.title(), "Kept out")
        XCTAssertEqual(status.detail(resets: "December 1", period: .thisMonth, totalBlocked: true), reached)
    }

    func testAPausedDeviceSaysBothReasonsAndNoWayBack() {
        for (pause, title) in [(WireGuardSetup.Pause.byYou, "Paused"), (.atLimit, "Paused at its limit")] {
            let status = DeviceStatus(paused(pause), connected: [], keptOut: false, totalBlocked: true)
            XCTAssertEqual(status, .paused(pause))
            XCTAssertEqual(status.title(), title)
            XCTAssertEqual(status.detail(resets: "December 1", period: .thisMonth, totalBlocked: true), also)
        }
        let timed = DeviceStatus(paused(.until(Date(timeIntervalSince1970: 0))), connected: [], keptOut: false, totalBlocked: true)
        XCTAssertEqual(timed.detail(resets: "December 1", period: .thisMonth, totalBlocked: true), also)
    }

    private func proxy(_ proxy: WireGuardSetup.Proxy = WireGuardSetup.Proxy(), hotspotOn: Bool = true) -> ProxyStatus {
        ProxyStatus(proxy, stats: ProxyStats(open: 2), hotspotOn: hotspotOn, keptOut: false, totalBlocked: true)
    }

    func testTheProxyIsKeptOutByTheTotal() {
        let status = proxy()
        XCTAssertEqual(status.state, .totalBlocked)
        XCTAssertEqual(proxy(hotspotOn: false).state, .totalBlocked)
        XCTAssertEqual(status.label(), "Kept out, total limit")
        XCTAssertEqual(status.title(), "Kept out")
        XCTAssertEqual(status.look, .totalBlocked)
        XCTAssertFalse(status.inUse)
        XCTAssertFalse(status.letsThrough)
        XCTAssertEqual(status.detail(resets: "December 1", period: .thisMonth, totalBlocked: true), reached)
        let paused = proxy(WireGuardSetup.Proxy(paused: .byYou))
        XCTAssertEqual(paused.state, .paused(.byYou))
        XCTAssertEqual(paused.detail(resets: "December 1", period: .thisMonth, totalBlocked: true), also)
    }

    func testAddADeviceOffersNoResumeUnderTheTotal() {
        XCTAssertEqual(ProxyStatus.Blocked.paused.underTotal().text, "The proxy is paused.")
        XCTAssertNil(ProxyStatus.Blocked.paused.underTotal().button)
        XCTAssertEqual(ProxyStatus.Blocked.atLimit.underTotal().text, "The proxy is paused at its data limit.")
        XCTAssertNil(ProxyStatus.Blocked.atLimit.underTotal().button)
        XCTAssertEqual(ProxyStatus.Blocked.off.underTotal().text, ProxyStatus.Blocked.off.text)
        XCTAssertEqual(ProxyStatus.Blocked.off.underTotal().button, Copy.turnOnProxy)
    }

    // MARK: Add a device

    private func progress(_ peer: WireGuardSetup.Peer?, connected: Set<String> = [], totalBlocked: Bool = true) -> AddDeviceProgress {
        AddDeviceProgress(ready: ipad.id, peers: peer.map { [$0] } ?? [], connected: connected, hotspotOn: true, totalBlocked: totalBlocked)
    }

    func testAddADeviceFinishesSetUpAndDoesntSayItWorks() {
        let waiting = progress(nil), claimed = progress(ipad)
        XCTAssertFalse(waiting.heldByTotal, "nothing to hold yet")
        XCTAssertTrue(claimed.heldByTotal)
        XCTAssertFalse(claimed.finished)
        XCTAssertFalse(claimed.keepsScreenAwake, "it has its config")
        XCTAssertEqual(claimed.announcement(after: waiting), "iPad is set up, but the total data limit keeps it out")
        XCTAssertNil(claimed.announcement(after: claimed))
        XCTAssertFalse(progress(ipad, totalBlocked: false).heldByTotal)
        let held = progress(paused(.byYou))
        XCTAssertFalse(held.heldByTotal, "its own pause says it")
        XCTAssertTrue(held.heldByPause)
        XCTAssertEqual(AddDeviceProgress.totalEnd(replacing: false, until: "December 1"), "It has its config. \(reached)")
        XCTAssertEqual(AddDeviceProgress.totalEnd(replacing: true, until: "December 1"), "It has its new config. \(reached)")
    }

    /// Naming ends the sheet at Connected, so a held device doesn't start it: a count that resets with
    /// the sheet open goes back to waiting until the device connects.
    func testADeviceHeldByTheTotalIsNamedOnlyOnceItConnects() {
        var naming = AddDeviceNaming()
        naming.follow(progress(ipad))
        XCTAssertNil(naming.device)
        let reset = progress(ipad, totalBlocked: false)
        naming.follow(reset)
        XCTAssertFalse(reset.finished)
        XCTAssertFalse(reset.heldByTotal)
        XCTAssertNil(naming.device)
        naming.follow(progress(ipad, connected: [ipad.address], totalBlocked: false))
        XCTAssertEqual(naming.device, ipad.id)
        XCTAssertEqual(naming.draft, "iPad")
    }

    // MARK: Shortcuts

    func testShortcutsSayTheTotalBlocks() {
        var state = ShortcutReply.State(running: true, connected: 0, problem: nil)
        state.totalBlockedUntil = "December 1"
        XCTAssertEqual(ShortcutReply.status(state), reached)
        XCTAssertEqual(ShortcutReply.start(state, keptAlive: true), reached)
        state.running = false
        XCTAssertEqual(ShortcutReply.status(state), reached)
        XCTAssertEqual(ShortcutReply.start(state, keptAlive: true),
                       "Tether is ready. It starts sharing when a device joins Personal Hotspot in the next 10 minutes. \(reached)")
        state.stoppedByYou = true
        XCTAssertEqual(ShortcutReply.status(state), "Tether is stopped. Open it, or run Start Tether, to share again.")
    }

    func testShortcutsNeverSayItsBackNorLiftTheTotal() {
        let still = "The total data limit still blocks everything until December 1. To lift it, open Tether."
        XCTAssertEqual(ShortcutReply.resumed("iPad", totalBlockedUntil: "December 1"), "iPad isn't paused any more. \(still)")
        XCTAssertEqual(ShortcutReply.notPaused("iPad", totalBlockedUntil: "December 1"), "iPad isn't paused. \(still)")
        XCTAssertEqual(ShortcutReply.resumed("iPad"), "iPad can connect again.")
        let device = ShortcutReply.Device(id: UUID(), name: "iPad", status: "Paused")
        XCTAssertEqual(ShortcutReply.devices([device], totalBlockedUntil: "December 1"), "\(reached)\niPad: Paused")
        XCTAssertEqual(ShortcutReply.devices([device]), "iPad: Paused")
        XCTAssertEqual(ShortcutReply.devices([], totalBlockedUntil: "December 1"), "\(reached)\nTether has no devices yet. Add one in Tether.")
    }

    // MARK: Widgets and the Live Activity

    private func widget(sharing: Bool = true, awake: Bool = true, problem: WidgetProblem? = nil) -> WidgetState {
        var state = WidgetState(sharing: sharing, awake: awake, problem: problem, vpn: true)
        state.totalBlocked = true
        return state
    }

    func testTheWidgetsShowPausedAtTheTotal() {
        for state in [widget(), widget(sharing: false)] {
            XCTAssertEqual(state.title, "Paused")
            XCTAssertEqual(state.detail, "Total data limit reached")
        }
        XCTAssertEqual(widget(sharing: false, awake: false).title, "Stopped")
        XCTAssertEqual(widget(sharing: false, problem: .keysLocked).title, "Not running")
        var vpnToo = widget()
        vpnToo.blockedWithoutVPN = true
        XCTAssertEqual(vpnToo.title, "Paused")
    }

    /// A state an older Tether wrote has no total in it.
    func testAnOlderStateReadsAsNotAtTheTotal() throws {
        let old = Data(#"{"sharing":true,"awake":true,"connected":[],"vpn":false,"blockedWithoutVPN":false}"#.utf8)
        let state = try JSONDecoder().decode(WidgetState.self, from: old)
        XCTAssertNotEqual(state.totalBlocked, true)
        XCTAssertEqual(state.title, "No device connected")
        XCTAssertEqual(try JSONDecoder().decode(WidgetState.self, from: JSONEncoder().encode(widget())), widget())
    }

    func testTheLiveActivityShowsPausedAtTheTotal() {
        XCTAssertEqual(WidgetState.activityHeadline(sharing: true, count: 0, blockedWithoutVPN: false, totalBlocked: true, problem: nil),
                       "Paused, total data limit reached")
        XCTAssertEqual(WidgetState.activityHeadline(sharing: false, count: 0, blockedWithoutVPN: false, totalBlocked: true, problem: nil),
                       "Paused, total data limit reached")
        XCTAssertEqual(WidgetState.activityHeadline(sharing: false, count: 0, blockedWithoutVPN: false, totalBlocked: true, problem: .keysLocked),
                       "Not running")
        XCTAssertEqual(WidgetState.activityLine(sharing: true, count: 0, names: [], totalBlocked: true, problem: nil), "Open Tether to lift it")
        XCTAssertTrue(LiveActivityFacts(state: widget(), sessionSharing: true).totalBlocked)
        XCTAssertFalse(LiveActivityFacts(state: WidgetState(sharing: true), sessionSharing: true).totalBlocked)
    }

    // MARK: Restore

    private func backup(total: UInt64??) -> TetherBackup {
        var backup = TetherBackup(setup: WireGuardSetup.new(), settings: nil, made: Date(), app: "1.16")
        backup.totalLimit = total.map { TetherBackup.TotalLimit(bytes: $0) }
        return backup
    }

    func testARestoreListsAChangedTotalLimit() {
        let ten: UInt64 = 10_000_000_000, five: UInt64 = 5_000_000_000
        let change = backup(total: .some(ten)).totalLimitChange(from: five, used: 0)
        XCTAssertEqual(change?.title, "Total limit")
        XCTAssertEqual(change?.id, "Total limit")
        XCTAssertEqual(change?.shown, "5 GB → 10 GB")
        XCTAssertEqual(change?.notice, false)
        XCTAssertEqual(backup(total: .some(nil)).totalLimitChange(from: five, used: 0)?.shown, "5 GB → None")
        XCTAssertEqual(backup(total: .some(five)).totalLimitChange(from: nil, used: 6_000_000_000)?.shown,
                       "None → 5 GB. Nothing gets through")
        XCTAssertEqual(backup(total: .some(five)).totalLimitChange(from: nil, used: five)?.shown, "None → 5 GB. Nothing gets through")
        XCTAssertEqual(backup(total: .some(five)).totalLimitChange(from: nil, used: five - 1)?.shown, "None → 5 GB")
        XCTAssertNil(backup(total: .some(five)).totalLimitChange(from: five, used: 6_000_000_000), "the same one")
        XCTAssertNil(backup(total: nil).totalLimitChange(from: five, used: 0), "a backup from before there was one")
    }
}

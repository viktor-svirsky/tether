import XCTest
@testable import TetherCore

final class ShortcutReplyTests: XCTestCase {
    private typealias State = ShortcutReply.State

    func testStatusCountsTheConnectedDevices() {
        XCTAssertEqual(ShortcutReply.status(State(running: false, connected: 0)), "Tether is waiting for a device on the hotspot.")
        XCTAssertEqual(ShortcutReply.status(State(running: true, connected: 0)), "Tether is ready. No device is connected.")
        XCTAssertTrue(State(running: true, connected: 0).sharing, "the Boolean an automation goes by stays")
        XCTAssertEqual(ShortcutReply.status(State(running: true, connected: 1)), "Tether is sharing with 1 device.")
        XCTAssertEqual(ShortcutReply.status(State(running: true, connected: 3)), "Tether is sharing with 3 devices.")
    }

    /// A device on the proxy uses Tether too. The proxy can't tell its devices apart, so it's named, not counted.
    func testStatusCountsTheProxyWhileAConnectionIsOpenOnIt() {
        XCTAssertEqual(ShortcutReply.status(State(running: true, connected: 0, proxyInUse: true)), "Tether is sharing. The proxy is in use.")
        XCTAssertEqual(ShortcutReply.status(State(running: true, connected: 1, proxyInUse: true)), "Tether is sharing with 1 device and the proxy.")
        XCTAssertEqual(ShortcutReply.status(State(running: true, connected: 2, proxyInUse: true)), "Tether is sharing with 2 devices and the proxy.")
    }

    /// Only share through a VPN is on and no VPN is: sharing, but nothing gets through (#277).
    func testStatusSaysWhenNoVPNKeepsTheDevicesOut() {
        XCTAssertEqual(ShortcutReply.status(State(running: true, connected: 0, blockedWithoutVPN: true)),
                       "No VPN is on, so Tether keeps every device out until one is.")
    }

    func testStatusSaysAWidgetStoppedIt() {
        XCTAssertEqual(ShortcutReply.status(State(running: false, connected: 0, idleStopped: true, stoppedByYou: true)),
                       "Tether is stopped. Open it, or run Start Tether, to share again.")
    }

    /// After Stop Tether: stopped is stopped, whatever it was doing, also with keys that can't be read.
    /// A stop Tether made earlier keeps its own reason, since Stop didn't replace it.
    func testStopSaysTetherIsStopped() {
        let stopped = "Tether is stopped. Open it, or run Start Tether, to share again."
        XCTAssertEqual(ShortcutReply.stop(State(running: false, connected: 0, idleStopped: true, stoppedByYou: true)), stopped)
        XCTAssertEqual(ShortcutReply.stop(State(running: false, connected: 0, problem: .keysLocked, idleStopped: true, stoppedByYou: true)), stopped)
        XCTAssertEqual(ShortcutReply.stop(State(running: false, connected: 0, idleStopped: true, lowBattery: true)),
                       "Tether stopped sharing at low battery. Open Tether to share again.")
        XCTAssertEqual(ShortcutReply.stop(State(running: false, connected: 0, idleStopped: true)),
                       "Tether stopped sharing while idle. Open it, or run Start Tether, to share again.")
    }

    /// Open on screen, or behind Control Center, nothing stops, sharing or not.
    func testStopWhileTetherIsOpenSaysItDidNothing() {
        let refused = "Stop does nothing while Tether is open. To stop, turn off Personal Hotspot."
        XCTAssertEqual(ShortcutReply.stop(State(running: true, connected: 1)), refused)
        XCTAssertEqual(ShortcutReply.stop(State(running: false, connected: 0)), refused)
    }

    /// In the status card's words (M9): the reason, then what to do.
    func testStatusPassesOnWhyWireGuardIsNotRunning() {
        XCTAssertEqual(ShortcutReply.status(State(running: true, connected: 0, problem: .portTaken)),
                       "Port 51820 is taken. Something else on this iPhone uses it. Turn off other VPN or WireGuard tunnels here, or restart the iPhone. Tether tries again by itself.")
    }

    /// The saved keys' problems hold with the hotspot off too, as on Home: nothing can start until they're solved.
    func testStatusPassesOnAKeyProblemWithTheHotspotOff() {
        XCTAssertEqual(ShortcutReply.status(State(running: false, connected: 0, problem: .keysLocked)),
                       "Tether can't read its keys yet. iOS opens them after the first unlock since a restart. Tether tries again by itself. If this stays for a minute, restart the iPhone.")
    }

    /// Stopped while idle, a device may be on the hotspot, but Tether waits to be opened (#76).
    func testStatusSaysSharingStoppedWhileIdle() {
        XCTAssertEqual(ShortcutReply.status(State(running: false, connected: 0, idleStopped: true)),
                       "Tether stopped sharing while idle. Open it, or run Start Tether, to share again.")
    }

    /// Stopped at the battery level (#311): Start Tether won't share until it's charging, opening it will.
    func testStatusSaysSharingStoppedAtLowBattery() {
        XCTAssertEqual(ShortcutReply.status(State(running: false, connected: 0, idleStopped: true, lowBattery: true)),
                       "Tether stopped sharing at low battery. Open Tether to share again.")
    }

    /// Stopped when unplugged (#362): plugging in lets Start Tether share again.
    func testStatusSaysSharingStoppedWhenUnplugged() {
        XCTAssertEqual(ShortcutReply.status(State(running: false, connected: 0, idleStopped: true, lowBattery: true, unplugged: true)),
                       "Tether stopped sharing when the iPhone was unplugged. Plug it in and run Start Tether, or open Tether, to share again.")
    }

    func testStartAtLowBatteryRefuses() {
        XCTAssertEqual(ShortcutReply.lowBatteryStart(.twenty),
                       "Tether stopped sharing at low battery. Charge the iPhone first, or open Tether to share again.")
        XCTAssertEqual(ShortcutReply.lowBatteryStart(.unplugged),
                       "Tether stopped sharing because the iPhone isn't charging. Plug it in first, or open Tether to share again.")
    }

    /// The sound didn't start on a cold launch: iOS suspends Tether after the action, so a shortcut
    /// mustn't be told it's sharing (#164).
    func testStatusSaysWhenTetherCantKeepRunning() {
        let state = State(running: true, connected: 0, keptAlive: false)
        XCTAssertFalse(state.sharing)
        XCTAssertEqual(ShortcutReply.status(state), "Tether couldn't keep running in the background. Open it once.")
    }

    func testSharingNeedsWireGuardRunning() {
        XCTAssertTrue(State(running: true, connected: 0).sharing)
        XCTAssertFalse(State(running: true, connected: 0, problem: .keysLocked).sharing)
        XCTAssertFalse(State(running: false, connected: 0).sharing)
    }

    func testStartWithoutTheHotspotSaysHowLongItWaits() {
        XCTAssertEqual(ShortcutReply.start(State(running: false, connected: 0), keptAlive: true),
                       "Tether is ready. It starts sharing when a device joins Personal Hotspot in the next 10 minutes.")
    }

    func testStartWithTheHotspotOnSaysItShares() {
        XCTAssertEqual(ShortcutReply.start(State(running: true, connected: 2), keptAlive: true), "Tether is sharing with 2 devices.")
    }

    func testStartThatCannotStayAliveAsksToOpenTether() {
        XCTAssertEqual(ShortcutReply.start(State(running: true, connected: 0), keptAlive: false),
                       "Tether couldn't keep running in the background. Open it once.")
    }
}

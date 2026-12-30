import Foundation

/// What the Shortcuts actions (Shortcuts.swift) say back. Foundation only, so `swift test` covers it.
enum ShortcutReply {
    /// Where Tether stands. `problem` is why WireGuard isn't running, see `Model.wireGuardProblem`.
    struct State: Equatable {
        var running: Bool
        var connected: Int
        var problem: WireGuardProblem?
        /// A connection is open on the proxy. Its devices can't be told apart, so they aren't in `connected`.
        var proxyInUse = false
        /// Sharing stopped after a time with no device connected, see `IdleStop`.
        var idleStopped = false
        /// Stop on a widget, in Control Center or in Shortcuts stopped it, see `HotspotSession.stopNow`.
        var stoppedByYou = false
        /// The battery stopped it, see `LowBatteryStop` (#311).
        var lowBattery = false
        /// That stop was When unplugged (#362), so plugging in lets Start Tether share again.
        var unplugged = false
        /// The silent sound plays while the hotspot is on. Without it iOS suspends Tether as soon as
        /// the action ends, so it isn't sharing for long (#164).
        var keptAlive = true
        /// Only share through a VPN is on and no VPN is, so no device gets through.
        var blockedWithoutVPN = false
        /// The total limit is reached (#512): the day the count starts over, like "December 1".
        var totalBlockedUntil: String?
        /// Stop Tether just ended sharing on a Wi-Fi network, see `HotspotSession.shortcutStop`.
        var wifiStopped = false
        /// What Stop Tether gives back.
        var stopped: Bool { idleStopped || wifiStopped }
        /// The hotspot is on, WireGuard runs and Tether stays running. `running` alone is only the hotspot.
        var sharing: Bool { running && problem == nil && keptAlive }
    }

    /// After Start Tether. `keptAlive` is false when the silent sound couldn't start, and then iOS
    /// suspends Tether again as soon as the action ends.
    static func start(_ state: State, keptAlive: Bool) -> String {
        if !keptAlive { return WidgetProblem.cantStay.text }
        if state.running { return status(state) }
        let minutes = Int(KeepAlivePolicy.grace / 60)
        let ready = String(localized: "Tether is ready. It starts sharing when a device joins Personal Hotspot in the next \(minutes) minutes.", bundle: Copy.bundle)
        return state.totalBlockedUntil.map { Copy.sentences(ready, Copy.totalReached(until: $0)) } ?? ready
    }

    /// After Start Tether below the battery level, not charging, see `HotspotSession.startRefusedAtLowBattery`.
    static func lowBatteryStart(_ level: LowBatteryStop.Level) -> String {
        level == .unplugged
            ? String(localized: "Tether stopped sharing because the iPhone isn't charging. Plug it in first, or open Tether to share again.", bundle: Copy.bundle)
            : String(localized: "Tether stopped sharing at low battery. Charge the iPhone first, or open Tether to share again.", bundle: Copy.bundle)
    }

    /// After Stop Tether. From the background a Stop leaves Tether stopped whatever it was doing, so
    /// the reply goes by that and not by what `stopNow` gives, which is true after a failed WireGuard
    /// start too. A stop Tether made earlier keeps its reason. With Tether on screen a Stop only ends
    /// sharing on a Wi-Fi network. Otherwise, not stopped, Tether is open, see `Model.stopNow`.
    static func stop(_ state: State) -> String {
        guard state.idleStopped else {
            return state.wifiStopped ? String(localized: "Wi-Fi sharing stopped", bundle: Copy.bundle) : Copy.stopIgnored
        }
        var stopped = state
        stopped.problem = nil // why WireGuard didn't start no longer matters
        return status(stopped)
    }

    static func status(_ state: State) -> String {
        // The status card's words (M9). The saved keys' problems show with the hotspot off too.
        if let problem = state.problem { return problem.text }
        if state.running, !state.keptAlive { return WidgetProblem.cantStay.text }
        if state.stoppedByYou { return String(localized: "Tether is stopped. Open it, or run Start Tether, to share again.", bundle: Copy.bundle) }
        if state.unplugged { return String(localized: "Tether stopped sharing when the iPhone was unplugged. Plug it in and run Start Tether, or open Tether, to share again.", bundle: Copy.bundle) }
        if state.lowBattery { return String(localized: "Tether stopped sharing at low battery. Open Tether to share again.", bundle: Copy.bundle) }
        if state.idleStopped { return String(localized: "Tether stopped sharing while idle. Open it, or run Start Tether, to share again.", bundle: Copy.bundle) }
        // Hotspot or not: nothing would get through once a device joins.
        if let resets = state.totalBlockedUntil { return Copy.totalReached(until: resets) }
        // iOS makes the hotspot's network only while a device is on it, so no device and the hotspot off look the same.
        guard state.running else { return String(localized: "Tether is waiting for a device on the hotspot.", bundle: Copy.bundle) }
        if state.blockedWithoutVPN { return String(localized: "No VPN is on, so Tether keeps every device out until one is.", bundle: Copy.bundle) }
        switch (state.connected, state.proxyInUse) {
        case (0, false): return String(localized: "Tether is sharing. No device is connected.", bundle: Copy.bundle)
        case (0, true): return String(localized: "Tether is sharing. The proxy is in use.", bundle: Copy.bundle)
        case let (n, false): return String(localized: "Tether is sharing with \(n) devices.", bundle: Copy.bundle)
        case let (n, true): return String(localized: "Tether is sharing with \(n) devices and the proxy.", bundle: Copy.bundle)
        }
    }

    /// One device in Tether's list, for List Tether Devices and the device picker in Pause and
    /// Resume Tether Device (#310). `status` is what its row says, see `DeviceStatus.label`.
    struct Device: Equatable {
        var id: UUID
        var name: String
        var status: String
    }

    /// After List Tether Devices: one line each, in the words of the device rows. Nil for a saved list
    /// that can't be read now.
    static func devices(_ devices: [Device]?, totalBlockedUntil: String? = nil) -> String {
        guard let devices else { return unreadable }
        guard !devices.isEmpty else { return String(localized: "Tether has no devices yet. Add one in Tether.", bundle: Copy.bundle) }
        let lines = devices.map { String(localized: "\($0.name): \($0.status)", bundle: Copy.bundle) }
        return ([totalBlockedUntil.map { Copy.totalReached(until: $0) }].compactMap { $0 } + lines).joined(separator: "\n")
    }

    /// After Pause Tether Device. `until` is when the pause ends, as the row says it, nil for one
    /// that lasts until it's resumed. A device already paused takes the new length.
    static func paused(_ name: String, until: String?, wasPaused: Bool) -> String {
        guard let until else {
            return wasPaused ? String(localized: "\(name) was already paused. It's now paused until you resume it.", bundle: Copy.bundle) : String(localized: "\(name) is paused until you resume it.", bundle: Copy.bundle)
        }
        return wasPaused ? String(localized: "\(name) was already paused. It's now paused until \(until).", bundle: Copy.bundle) : String(localized: "\(name) is paused until \(until).", bundle: Copy.bundle)
    }

    /// After Resume Tether Device. At the total limit (#512) it isn't back, and no action lifts that.
    static func resumed(_ name: String, totalBlockedUntil: String? = nil) -> String {
        guard let totalBlockedUntil else { return String(localized: "\(name) can connect again.", bundle: Copy.bundle) }
        return Copy.sentences(String(localized: "\(name) isn't paused any more.", bundle: Copy.bundle), stillBlocked(until: totalBlockedUntil))
    }

    static func notPaused(_ name: String, totalBlockedUntil: String? = nil) -> String {
        let reply = String(localized: "\(name) isn't paused.", bundle: Copy.bundle)
        return totalBlockedUntil.map { Copy.sentences(reply, stillBlocked(until: $0)) } ?? reply
    }

    private static func stillBlocked(until resets: String) -> String {
        String(localized: "The total data limit still blocks everything until \(resets). To lift it, open Tether.", bundle: Copy.bundle)
    }

    /// The saved devices can't be read now: before the first unlock after a restart, or saved by a
    /// version this one can't read. Tether's screen says which.
    static var unreadable: String { String(localized: "Tether can't read its devices right now. Open Tether to see why.", bundle: Copy.bundle) }

    /// Removed since the shortcut picked it, by the name the shortcut has for it.
    static func gone(_ name: String) -> String { String(localized: "Tether has no device called \(name) any more.", bundle: Copy.bundle) }

    /// The pause or resume couldn't be saved, so nothing changed.
    static var notSaved: String { String(localized: "Tether couldn't save the change. Try again on the device's screen in Tether.", bundle: Copy.bundle) }
}

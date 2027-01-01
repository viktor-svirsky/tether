import Foundation

/// What the status card at the top of Home says (H1, M9): one state, with its title, the line under
/// it and the text under that. Foundation only, so `swift test` covers the words.
enum HomeStatus: Equatable {
    /// iOS blocks Tether's replies to the devices: nothing works until Local Network is on.
    case localNetworkOff
    /// WireGuard isn't running, see `WireGuardProblem`. The saved keys' problems show with the
    /// hotspot off too: until they're solved nothing can start.
    case problem(WireGuardProblem)
    /// The total limit is reached (#512): nothing gets through until `resets`, or until it's lifted,
    /// hotspot or not. `vpnLine` says a VPN is missing too.
    case totalReached(resets: String, vpnLine: String?)
    /// Sharing, but Only share through a VPN keeps every device out while no VPN is on.
    case keptOut(onlyFamily: Interfaces.Family?)
    case sharing
    /// No device on the hotspot, which iOS makes look the same as the hotspot off.
    case waiting

    /// Local Network off comes first, hotspot or not, then a reason WireGuard isn't running, then
    /// the total limit. `totalBlockedUntil` is when the count resets, while that limit blocks.
    init(localNetworkDenied: Bool, problem: WireGuardProblem?, sharing: Bool, blockedWithoutVPN: Bool, onlyFamily: Interfaces.Family?,
         totalBlockedUntil: String? = nil) {
        if localNetworkDenied {
            self = .localNetworkOff
        } else if let problem {
            self = .problem(problem)
        } else if let totalBlockedUntil {
            self = .totalReached(resets: totalBlockedUntil, vpnLine: blockedWithoutVPN ? VPNText.keptOutLine(onlyFamily: onlyFamily) : nil)
        } else if sharing {
            self = blockedWithoutVPN ? .keptOut(onlyFamily: onlyFamily) : .sharing
        } else {
            self = .waiting
        }
    }

    var title: String {
        switch self {
        case .localNetworkOff: String(localized: "Devices can't connect", bundle: Copy.bundle)
        case let .problem(problem): problem.title
        case .keptOut: Copy.keptOut
        case .totalReached: String(localized: "Total limit reached", bundle: Copy.bundle)
        case .sharing: String(localized: "Sharing", bundle: Copy.bundle)
        case .waiting: Copy.waitingForDevice
        }
    }

    /// The line under the title. Nil while sharing, where `UsingTether.headline` says who uses it,
    /// and while waiting, where the hint says what to do.
    var line: String? {
        switch self {
        case .localNetworkOff: String(localized: "Local Network is off for Tether", bundle: Copy.bundle)
        case let .problem(problem): problem.line
        case let .keptOut(family): VPNText.keptOutLine(onlyFamily: family)
        case let .totalReached(resets, _): String(localized: "Nothing gets through until \(resets).", bundle: Copy.bundle)
        case .sharing, .waiting: nil
        }
    }

    /// The text under the line, only while the devices are kept out: what to do, before the link to
    /// Settings (`Copy.openTetherSettings`). At the total limit, that there's no VPN either.
    var body: String? {
        switch self {
        case let .keptOut(family): VPNText.blocked(onlyFamily: family)
        case let .totalReached(_, vpnLine): vpnLine
        default: nil
        }
    }

    /// The live dot and the speeds: only while something can get through.
    var live: Bool { self == .sharing }

    /// The waiting hint on Home (H2), after the way to turn on the hotspot: Tether sleeps once it's
    /// left for `KeepAlivePolicy.grace` with no device, which nothing said.
    static var sleepHint: String {
        String(localized: "Open Tether before you turn the hotspot on. It waits \(WakeHelp.minutes) minutes after you leave it, then sleeps. To wake it without opening it, see Settings > Help.", bundle: Copy.bundle)
    }
}

/// Settings > Help > Start without opening Tether (H2): the ways to wake Tether from outside it.
enum WakeHelp {
    /// How long each way keeps Tether awake for the hotspot, `KeepAlivePolicy.grace`.
    static var minutes: Int { Int(KeepAlivePolicy.grace / 60) }

    static var title: String { String(localized: "Start without opening Tether", bundle: Copy.bundle) }

    static var lines: [String] {
        [
            String(localized: "Shortcuts: put Start Tether after Set Personal Hotspot, and run that shortcut.", bundle: Copy.bundle),
            String(localized: "Widget: add the Tether widget and tap Start.", bundle: Copy.bundle),
            String(localized: "Control Center: add the Tether button and turn it on.", bundle: Copy.bundle),
            String(localized: "Each one wakes Tether for \(minutes) minutes, the same as opening it.", bundle: Copy.bundle),
        ]
    }
}

/// A warning or a note on Home between the status card and Devices (M13), in one order, folded once
/// there are three or more. The notes stay until "Got it" (H3, M7, M11). The status card says the
/// rest: Local Network, WireGuard's problems and the VPN rule.
enum HomeNote: Equatable, Identifiable {
    /// The battery is at the stop level, see `BelowBatteryStop.text`.
    case lowBattery(String)
    /// A device knocks with a config that no longer works, see `HotspotSession.showsStaleConfig`.
    case staleConfig
    /// This build stops opening soon, see `AppExpiry.warning`.
    case expiry(String)
    /// Near the total limit, or lifted past it (#512), see `total`.
    case totalNear(String)
    case totalLifted(String)
    case lastStop(LastStop)
    /// Guests were removed at their time (#525).
    case guestEnded(WireGuardSetup.GuestNote)
    case stopIgnored
    /// Notifications were never asked about, and Tether has something to tell (M7).
    case offerNotifications
    /// Anonymous stats are on and this build sends them: shown once, before anything is sent (#431).
    case statsOn

    /// Its accessibility identifier: the old warnings keep theirs.
    var id: String {
        switch self {
        case .lowBattery: "battery.low"
        case .staleConfig: "stale.warning"
        case .expiry: "app.expiry"
        case .totalNear: "total.near"
        case .totalLifted: "total.lifted"
        case .lastStop: "note.lastStop"
        case .guestEnded: "note.guestEnded"
        case .stopIgnored: "note.stopIgnored"
        case .offerNotifications: "note.notifications"
        case .statsOn: "note.stats"
        }
    }

    /// Warnings first, then the notes, in this order.
    private var rank: Int {
        switch self {
        case .lowBattery: 0
        case .staleConfig: 1
        case .expiry: 2
        case .totalNear, .totalLifted: 3
        case .lastStop: 4
        case .guestEnded: 5
        case .stopIgnored: 6
        case .offerNotifications: 7
        case .statsOn: 8
        }
    }

    /// A note has "Got it", or for notifications "Allow notifications" and "Not now". A warning goes
    /// by itself once it's no longer true.
    var isNote: Bool { rank >= 4 }

    /// The total limit's quiet line (#512): near it, or lifted. While it blocks, the status card
    /// says so.
    static func total(limit: UInt64?, used: UInt64, lifted: Bool, blocked: Bool, period: Format.Period, resets: String) -> HomeNote? {
        guard let limit, !blocked else { return nil }
        if lifted { return .totalLifted(String(localized: "The total limit is lifted until \(resets).", bundle: Copy.bundle)) }
        guard LimitStanding(used: used, limit: limit) != .under else { return nil }
        return .totalNear(String(localized: "Near the total limit: \(Format.amount(used, of: limit, period)).", bundle: Copy.bundle))
    }

    func text(now: Date, calendar: Calendar, locale: Locale = .current) -> String {
        switch self {
        case let .lowBattery(text), let .expiry(text), let .totalNear(text), let .totalLifted(text): text
        case .staleConfig:
            String(localized: "A device is trying to connect with a config that no longer works. Delete its tunnel in WireGuard, then add the device again.", bundle: Copy.bundle)
        case let .lastStop(stop): stop.text(now: now, calendar: calendar, locale: locale)
        case let .guestEnded(note):
            if let name = note.name {
                String(localized: "\(name)'s guest time ended \(LastStop.when(note.at, now: now, calendar: calendar, locale: locale)). It was removed.", bundle: Copy.bundle)
            } else {
                String(localized: "The guest time ended for \(note.count) devices. They were removed.", bundle: Copy.bundle)
            }
        case .stopIgnored: Copy.stopIgnored
        case .offerNotifications: Copy.offerNotifications
        case .statsOn: Copy.statsNote
        }
    }

    /// The ones to show, in order, and the link for the rest: one or two all show, three or more
    /// show the first and "2 more", until the link is tapped (`expanded`).
    static func fold(_ notes: [HomeNote], expanded: Bool) -> (shown: [HomeNote], more: String?) {
        let sorted = notes.sorted { $0.rank < $1.rank }
        guard sorted.count >= 3, !expanded else { return (sorted, nil) }
        return (Array(sorted.prefix(1)), String(localized: "\(sorted.count - 1) more", bundle: Copy.bundle))
    }
}

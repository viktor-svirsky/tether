import Foundation

/// What Tether can tell in a notification. Each has its own switch, all on until turned off.
enum NoticeKind: String, CaseIterable {
    case connected, disconnected, sharingStopped, idleStopped, lowBattery, limit, closed, expiring

    /// The switch's label in Settings.
    var label: String {
        switch self {
        case .connected: String(localized: "A device connects", bundle: Copy.bundle)
        case .disconnected: String(localized: "A device disconnects", bundle: Copy.bundle)
        case .sharingStopped: String(localized: "Sharing stops with a problem", bundle: Copy.bundle)
        case .idleStopped: String(localized: "Sharing stops while idle", bundle: Copy.bundle)
        case .lowBattery: String(localized: "Sharing stops at low battery", bundle: Copy.bundle)
        case .limit: String(localized: "A data limit is near or reached", bundle: Copy.bundle)
        case .closed: String(localized: "iOS stops Tether in the background", bundle: Copy.bundle)
        case .expiring: String(localized: "Tether stops opening soon", bundle: Copy.bundle)
        }
    }

    /// Where its switch is saved in UserDefaults.
    var key: String { "notify.\(rawValue)" }

    func isOn(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }
}

/// One notification. A later one with the same `id` takes its place in Notification Center, so a
/// device that connects and then leaves shows only the last of the two.
struct Notice: Equatable {
    let kind: NoticeKind
    let id: String
    let title: String
    let body: String

    /// For the log Settings shares: the kind, never the title, which names the device (#162).
    var logLine: String { "notice: \(kind.rawValue)" }
}

/// A device near its data limit (90%), or paused at it, see `HotspotSession.checkLimits`, or all of
/// Tether's traffic near or at the total limit, see `followTotalLimit`. Each is made once a period for
/// a limit, so its `id` is told once.
struct LimitAlert: Equatable {
    enum Kind: String { case near, reached }

    /// Nil for the total.
    let device: WireGuardSetup.Peer.ID?
    let name: String
    let kind: Kind
    /// Both ways this period, and the limit, in bytes.
    let used: UInt64
    let limit: UInt64
    /// The running count, which ends when the count starts over, see `HotspotSession.period`.
    let period: DateInterval
    /// The proxy's notice says it works again, not connects again, like its screen, see `ProxyStatus.detail`.
    var proxy = false

    var resets: Date { period.end }

    var id: String {
        // The total's by the period's start, which a new reset day leaves alone.
        guard let device else { return "\(kind.rawValue)-total-\(Int(period.start.timeIntervalSince1970))-\(limit)" }
        return "\(kind.rawValue)-\(device)-\(Int(resets.timeIntervalSince1970))-\(limit)"
    }

    /// One notice per device, so "paused" takes the place of "near" in Notification Center.
    func notice(calendar: Calendar, locale: Locale = .current) -> Notice {
        let counted = Format.period(period, calendar: calendar, locale: locale)
        guard let device else { return totalNotice(counted: counted, calendar: calendar, locale: locale) }
        let name = proxy ? ProxyStatus.title : name
        let title: String, body: String
        switch kind {
        case .near:
            title = String(localized: "\(name) is near its limit", bundle: Copy.bundle)
            body = switch counted {
            case .thisMonth: String(localized: "It used \(Format.bytes(used)) of its \(Format.bytes(limit)) this month.", bundle: Copy.bundle)
            case let .since(day): String(localized: "It used \(Format.bytes(used)) of its \(Format.bytes(limit)) since \(day).", bundle: Copy.bundle)
            }
        case .reached:
            title = String(localized: "\(name) paused at its limit", bundle: Copy.bundle)
            let again = Self.day(resets, calendar: calendar, locale: locale)
            body = switch (counted, proxy) {
            case (.thisMonth, false): String(localized: "It used \(Format.bytes(limit)) this month. It connects again on \(again), or when you resume it.", bundle: Copy.bundle)
            case (.thisMonth, true): String(localized: "It used \(Format.bytes(limit)) this month. It works again on \(again), or when you resume it.", bundle: Copy.bundle)
            case let (.since(day), false): String(localized: "It used \(Format.bytes(limit)) since \(day). It connects again on \(again), or when you resume it.", bundle: Copy.bundle)
            case let (.since(day), true): String(localized: "It used \(Format.bytes(limit)) since \(day). It works again on \(again), or when you resume it.", bundle: Copy.bundle)
            }
        }
        return Notice(kind: .limit, id: "limit-\(device)", title: title, body: body)
    }

    /// One notice for the total, so "reached" takes the place of "near".
    private func totalNotice(counted: Format.Period, calendar: Calendar, locale: Locale) -> Notice {
        let title: String, body: String
        switch kind {
        case .near:
            title = String(localized: "Total data is near its limit", bundle: Copy.bundle)
            body = switch counted {
            case .thisMonth: String(localized: "Tether used \(Format.bytes(used)) of its \(Format.bytes(limit)) total limit this month.", bundle: Copy.bundle)
            case let .since(day): String(localized: "Tether used \(Format.bytes(used)) of its \(Format.bytes(limit)) total limit since \(day).", bundle: Copy.bundle)
            }
        case .reached:
            title = String(localized: "Total data limit reached", bundle: Copy.bundle)
            let again = Self.day(resets, calendar: calendar, locale: locale)
            body = switch counted {
            case .thisMonth: String(localized: "Tether used \(Format.bytes(limit)) this month. Nothing goes through it until \(again), or until you lift the limit.", bundle: Copy.bundle)
            case let .since(day): String(localized: "Tether used \(Format.bytes(limit)) since \(day). Nothing goes through it until \(again), or until you lift the limit.", bundle: Copy.bundle)
            }
        }
        return Notice(kind: .limit, id: "limit-total", title: title, body: body)
    }

    /// "December 1" in the US, "1 December" in the UK: the day and the month, as the region writes them.
    static func day(_ date: Date, calendar: Calendar, locale: Locale = .current) -> String {
        date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).day().month(.wide))
    }
}

/// Decides what to tell, round by round: a device that connects or leaves, sharing that stops while
/// devices were connected, and the build about to stop opening, once a day. `Model` gives it every
/// watcher round. On screen it tells nothing, since the screen shows the same, but it keeps up, so
/// leaving the screen doesn't tell what was seen there, and it says when it would have told
/// something, the moment to ask for permission. Foundation only, with the clock passed in, so
/// `swift test` covers it.
struct Notifier {
    /// A device that leaves is told once it has been gone this long. It's a second wait on top of the
    /// server's: connected already means a handshake in the last 3 minutes, so it's told 3 to 6
    /// minutes after it went, and one that comes back meanwhile isn't told at all.
    static let goneFor: TimeInterval = 3 * 60
    /// One device is told about at most once in this long. A change in between waits, and is told
    /// only if it still holds then, so a device that comes and goes posts once.
    static let quietFor: TimeInterval = 5 * 60
    /// WireGuard that stops and starts again within this long isn't told. A hotspot that goes waits
    /// `goneFor` instead: its network also goes when the last device leaves it, which is one device
    /// leaving.
    static let stoppedFor: TimeInterval = 60
    /// The last day the expiry was told or shown on screen, saved so a relaunch doesn't tell it again.
    static let expiryKey = "notify.expiryDay"

    /// What one round sees.
    struct Round {
        var now: Date
        var onScreen: Bool
        /// Personal Hotspot is on. With `sharing` false, WireGuard isn't running.
        var hotspot: Bool
        var sharing: Bool
        var devices: [WireGuardSetup.Peer]
        /// The tunnel addresses with a recent handshake.
        var connected: Set<String>
        var expires: Date? = nil
        /// When the installed profile was made, see `AppExpiry.Profile`.
        var installed: Date? = nil
        /// Sharing stopped after a time with no device connected, see `IdleStop`, or at low battery.
        var idleStopped: IdleStopped? = nil
        /// Devices near or at their data limit this month, see `LimitAlert`.
        var limitAlerts: [LimitAlert] = []
        /// Every device is kept out, see `HotspotSession.keptOut`.
        var keptOut = false
    }

    private struct Device {
        /// Connected, as last told, or as the screen showed it.
        var told: Bool
        /// When it left the connected list. Nil while it's on it.
        var goneSince: Date?
        var lastPost: Date?
    }

    private let defaults: UserDefaults
    private let calendar: Calendar
    private var devices: [WireGuardSetup.Peer.ID: Device] = [:]
    /// The first round only learns how things are: a device connected at launch isn't news.
    private var seen = false
    /// When sharing stopped. Nil while sharing.
    private var stoppedSince: Date?
    /// The idle stop last told, so each is told once.
    private var toldIdleStop: IdleStopped?
    /// The limit alerts told, or seen on screen, by `LimitAlert.id`.
    private var toldLimits: Set<String> = []
    /// The last round was on screen and saw something it would have told in the background. `Model`
    /// offers notifications on Home then, see `NoticeOffer`.
    private(set) var wouldTell = false

    init(defaults: UserDefaults, calendar: Calendar = .autoupdatingCurrent) { // see HotspotSession.calendar
        self.defaults = defaults
        self.calendar = calendar
    }

    /// What to post now. Empty on screen.
    mutating func check(_ round: Round) -> [Notice] {
        wouldTell = false
        var notices: [Notice] = []
        if round.sharing {
            stoppedSince = nil
            // Kept out for want of a VPN, a device that connects isn't using this iPhone's data, so
            // it's told once it gets through. Nothing is told as gone for the VPN going either.
            if round.keptOut { followKeptOut(round) } else { notices += checkDevices(round) }
        } else if round.idleStopped?.byYou == true || round.idleStopped?.lowBattery != nil {
            // Stop on a widget: the devices are gone because the person said so, nothing to tell. At
            // low battery its own notice says why, see `checkIdleStop`.
            stoppedSince = nil
            for id in devices.keys {
                devices[id]?.told = false
                devices[id]?.goneSince = nil
            }
        } else {
            notices += checkStopped(round)
        }
        notices += checkIdleStop(round)
        notices += checkLimits(round)
        notices += checkExpiry(round)
        seen = true
        return notices
    }

    /// How long since `since`. A time in the future, left by a clock set back, counts as long ago, so
    /// no wait gets stuck on it.
    private static func elapsed(since: Date, now: Date) -> TimeInterval {
        let d = now.timeIntervalSince(since)
        return d < 0 ? .infinity : d
    }

    /// The device's last notification was `quietFor` ago or more.
    private static func quiet(_ device: Device, now: Date) -> Bool {
        device.lastPost.map { elapsed(since: $0, now: now) >= quietFor } ?? true
    }

    /// While the devices are kept out nothing is told, but when each left is still kept, so what's
    /// told once they get through waits as long as it would have: a device that left then is told
    /// `goneFor` after it left, and one that came back isn't told as gone from before.
    private mutating func followKeptOut(_ round: Round) {
        devices = devices.filter { id, _ in round.devices.contains { $0.id == id } }
        for peer in round.devices {
            let connected = round.connected.contains(peer.address)
            var device = devices[peer.id] ?? Device(told: seen ? false : connected)
            if connected { device.goneSince = nil } else if device.goneSince == nil { device.goneSince = round.now }
            devices[peer.id] = device
        }
    }

    /// Each device's state goes to the screen's at once, and to a notification only once it holds:
    /// gone for `goneFor`, and `quietFor` after that device's last notification.
    private mutating func checkDevices(_ round: Round) -> [Notice] {
        devices = devices.filter { id, _ in round.devices.contains { $0.id == id } } // removed devices
        var notices: [Notice] = []
        for peer in round.devices {
            let connected = round.connected.contains(peer.address)
            // New to the owner, wherever it's first seen: a device added on screen is listed already
            // connected. At launch it's simply how things are.
            var device = devices[peer.id] ?? Device(told: seen ? false : connected)
            if connected { device.goneSince = nil } else if device.goneSince == nil { device.goneSince = round.now }
            defer { devices[peer.id] = device }
            if round.onScreen {
                // The moment to ask: a change the background would tell, now or, for a device gone, in 3 minutes.
                if connected != device.told, (connected ? NoticeKind.connected : .disconnected).isOn(in: defaults) { wouldTell = true }
                device.told = connected
                continue
            }
            let held = device.told && device.goneSince.map { Self.elapsed(since: $0, now: round.now) < Self.goneFor } ?? false
            let now = connected || held
            guard now != device.told, Self.quiet(device, now: round.now) else { continue }
            device.told = now
            let kind: NoticeKind = now ? .connected : .disconnected
            guard kind.isOn(in: defaults) else { continue }
            device.lastPost = round.now
            notices.append(Notice(kind: kind, id: "device.\(peer.id.uuidString)",
                                  title: now ? String(localized: "\(peer.name) connected", bundle: Copy.bundle) : String(localized: "\(peer.name) disconnected", bundle: Copy.bundle),
                                  body: now ? String(localized: "It's using this iPhone's data now.", bundle: Copy.bundle) : String(localized: "It left a few minutes ago.", bundle: Copy.bundle)))
        }
        return notices
    }

    /// Once sharing has been off for `stoppedFor`, or `goneFor` when the hotspot went, the devices
    /// still counted as connected are told. When the hotspot went, each is told as disconnected:
    /// its network also goes when the last device leaves it, so Tether can't tell the hotspot turned
    /// off from a device that left, and disconnected is true either way. When WireGuard stopped,
    /// they're told in one notification. After that, or as soon as the screen shows it, nobody
    /// counts as connected, so each device that comes back is told.
    private mutating func checkStopped(_ round: Round) -> [Notice] {
        let since = stoppedSince ?? round.now
        stoppedSince = since
        let wait = round.hotspot ? Self.stoppedFor : Self.goneFor
        guard round.onScreen || Self.elapsed(since: since, now: round.now) >= wait else { return [] }
        let gone = round.devices.filter { devices[$0.id]?.told == true }
        let kind: NoticeKind = round.hotspot ? .sharingStopped : .disconnected
        let on = kind.isOn(in: defaults)
        if !round.onScreen, !round.hotspot {
            // Each device in its own notice, once its own quiet time is over. Until then it stays
            // counted as connected, and a later round tells it.
            var notices: [Notice] = []
            for peer in gone {
                guard var device = devices[peer.id], Self.quiet(device, now: round.now) else { continue }
                device.told = false
                device.goneSince = nil
                if on {
                    device.lastPost = round.now
                    notices.append(Notice(kind: .disconnected, id: "device.\(peer.id.uuidString)",
                                          title: String(localized: "\(peer.name) disconnected", bundle: Copy.bundle), body: String(localized: "It left a few minutes ago.", bundle: Copy.bundle)))
                }
                devices[peer.id] = device
            }
            return notices
        }
        for id in devices.keys {
            devices[id]?.told = false
            devices[id]?.goneSince = nil
        }
        if round.onScreen, !gone.isEmpty, on { wouldTell = true }
        guard !round.onScreen, !gone.isEmpty, on else { return [] }
        let names = gone.map(\.name)
        let body = switch names.count {
        case 1: String(localized: "WireGuard stopped while \(names[0]) was connected. Open Tether to see why.", bundle: Copy.bundle)
        case 2: String(localized: "WireGuard stopped while \(names[0]) and \(names[1]) were connected. Open Tether to see why.", bundle: Copy.bundle)
        default: String(localized: "WireGuard stopped while \(names.count) devices were connected. Open Tether to see why.", bundle: Copy.bundle)
        }
        return [Notice(kind: .sharingStopped, id: "sharing", title: String(localized: "Sharing stopped", bundle: Copy.bundle), body: body)]
    }

    /// Each idle or low battery stop once. It happens only in the background, since on screen nothing stops.
    private mutating func checkIdleStop(_ round: Round) -> [Notice] {
        guard let stopped = round.idleStopped, !stopped.byYou, stopped != toldIdleStop else { return [] }
        toldIdleStop = stopped
        if let level = stopped.lowBattery {
            guard !round.onScreen, NoticeKind.lowBattery.isOn(in: defaults) else { return [] }
            if level == .unplugged {
                return [Notice(kind: .lowBattery, id: "idleStop", title: String(localized: "Sharing stopped when unplugged", bundle: Copy.bundle),
                               body: String(localized: "The iPhone isn't charging. Open Tether to share again.", bundle: Copy.bundle))]
            }
            return [Notice(kind: .lowBattery, id: "idleStop", title: String(localized: "Sharing stopped at low battery", bundle: Copy.bundle),
                           body: String(localized: "The battery reached \(level.rawValue)%. Open Tether to share again.", bundle: Copy.bundle))]
        }
        guard !round.onScreen, NoticeKind.idleStopped.isOn(in: defaults) else { return [] }
        return [Notice(kind: .idleStopped, id: "idleStop", title: String(localized: "Sharing stopped while idle", bundle: Copy.bundle),
                       body: String(localized: "No device was connected for \(stopped.after.spelledOut). Open Tether to share again.", bundle: Copy.bundle))]
    }

    /// Each limit alert once. On screen the device's screen shows it, so it's the moment to ask.
    private mutating func checkLimits(_ round: Round) -> [Notice] {
        var notices: [Notice] = []
        for alert in round.limitAlerts where !toldLimits.contains(alert.id) {
            toldLimits.insert(alert.id)
            guard NoticeKind.limit.isOn(in: defaults) else { continue }
            if round.onScreen { wouldTell = true } else { notices.append(alert.notice(calendar: calendar)) }
        }
        return notices
    }

    /// Once a day within `AppExpiry.warnBefore`. A day the main screen showed the warning counts as told.
    private func checkExpiry(_ round: Round) -> [Notice] {
        guard let expires = round.expires, let when = AppExpiry.when(expires: expires, now: round.now, calendar: calendar) else { return [] }
        let today = calendar.startOfDay(for: round.now)
        guard defaults.object(forKey: Self.expiryKey) as? Date != today else { return [] }
        if round.onScreen {
            defaults.set(today, forKey: Self.expiryKey)
            return []
        }
        guard NoticeKind.expiring.isOn(in: defaults) else { return [] }
        defaults.set(today, forKey: Self.expiryKey)
        let told = AppExpiry.notice(when: when, created: round.installed, calendar: calendar)
        return [Notice(kind: .expiring, id: "expiry", title: told.title, body: told.body)]
    }
}

/// A notification that waits while Tether shares and shows if Tether stops. iOS doesn't tell an app
/// it's ending it in the background, and it can stop running it for good after a call or with too
/// little memory, so Tether keeps one set `delay` ahead and pushes it back every `pushBackEvery`.
/// Once Tether is gone nothing pushes it back, and it shows. Sharing that stops, or its switch
/// turned off, takes it away, and so does the first round after a launch, for one left behind.
struct ClosedAlarm {
    /// More than `pushBackEvery` plus a background round (15 s, see `KeepAlivePolicy`) and its
    /// tolerance, so a late round never lets it show.
    static let delay: TimeInterval = 3 * 60
    static let pushBackEvery: TimeInterval = 60
    static var notice: Notice {
        Notice(kind: .closed, id: "closed", title: String(localized: "Tether stopped sharing", bundle: Copy.bundle),
               body: String(localized: "Connections through Tether stop until it runs again.", bundle: Copy.bundle))
    }

    enum Action: Equatable {
        /// Show it after this long, in place of any waiting one, and take away one that showed.
        case set(after: TimeInterval)
        /// Take it away, waiting or shown.
        case clear
        case none
    }

    /// When it was last set. Nil while it isn't.
    private var setAt: Date?
    private var checked = false

    mutating func check(now: Date, sharing: Bool, on: Bool) -> Action {
        defer { checked = true }
        guard sharing, on else {
            let waiting = setAt != nil || !checked
            setAt = nil
            return waiting ? .clear : .none
        }
        if let setAt {
            let since = now.timeIntervalSince(setAt)
            if since >= 0, since < Self.pushBackEvery { return .none } // a clock set back pushes it back too
        }
        setAt = now
        return .set(after: Self.delay)
    }
}

/// Notification permission, as `NoticePoster` needs it.
enum NoticePermission {
    case notAsked, allowed, denied
}

extension NoticeKind {
    /// Settings' Notifications row (M6): how many switches are on once iOS allows them, or why none
    /// can be delivered.
    static func summary(_ permission: NoticePermission, defaults: UserDefaults) -> String {
        switch permission {
        case .notAsked: String(localized: "Not allowed yet", bundle: Copy.bundle)
        case .denied: String(localized: "Off in iOS Settings", bundle: Copy.bundle)
        case .allowed: String(localized: "\(allCases.filter { $0.isOn(in: defaults) }.count) on", bundle: Copy.bundle)
        }
    }
}

/// The note on Home that offers notifications (M7). iOS never asks by itself any more: when Tether
/// has something it would tell and iOS was never asked, Home offers it, and "Allow notifications"
/// shows the question. "Not now" hides it for good. Settings keeps its own Allow.
enum NoticeOffer {
    /// Saved by "Not now".
    static let declinedKey = "notify.offerDeclined"

    static func shows(wouldTell: Bool, permission: NoticePermission, defaults: UserDefaults) -> Bool {
        wouldTell && permission == .notAsked && !defaults.bool(forKey: declinedKey)
    }

    static func decline(in defaults: UserDefaults) {
        defaults.set(true, forKey: declinedKey)
    }
}

/// The system's notification center as `NoticePoster` uses it. The app passes the real one
/// (SettingsView.swift), the tests a fake.
@MainActor
protocol NoticeCenter: AnyObject {
    func permission() async -> NoticePermission
    /// Shows the system's question. True when allowed.
    func ask() async -> Bool
    func add(_ notice: Notice) async
    /// Shows it after this long, in place of one with its id that waits or showed.
    func schedule(_ notice: Notice, after: TimeInterval) async
    /// Takes away the notice with this id, waiting or shown.
    func remove(_ id: String)
}

/// Posts what `Notifier` decided, and asks for permission when the person taps Allow, on Home's note
/// (`NoticeOffer`) or in Settings. iOS shows the question only while Tether is on screen. Until then,
/// and after a no, nothing posts. iOS never asks twice.
@MainActor
final class NoticePoster {
    private let center: NoticeCenter
    /// The question while it's up, so a round that comes meanwhile doesn't ask again.
    private var asking: Task<Void, Never>?
    /// The last alarm action queued, see `queue`.
    private var alarm: Task<Void, Never>?

    init(center: NoticeCenter) {
        self.center = center
    }

    func post(_ notices: [Notice]) async {
        guard !notices.isEmpty, await center.permission() == .allowed else { return }
        for notice in notices { await center.add(notice) }
    }

    /// Does what `ClosedAlarm` decided, after what it decided before: a set still asking for the
    /// permission mustn't come after the clear of a later round, and leave one waiting.
    func queue(_ action: ClosedAlarm.Action) {
        let before = alarm
        alarm = Task { await before?.value; await apply(action) }
    }

    /// The queued alarm actions are done.
    func alarmDone() async { await alarm?.value }

    /// Without permission nothing waits, and nothing is asked: the alarm alone is no moment to ask.
    private func apply(_ action: ClosedAlarm.Action) async {
        switch action {
        case let .set(after):
            guard await center.permission() == .allowed else { return }
            await center.schedule(ClosedAlarm.notice, after: after)
        case .clear:
            center.remove(ClosedAlarm.notice.id)
        case .none:
            break
        }
    }

    func askIfNotAsked() async {
        if let asking { return await asking.value }
        guard await center.permission() == .notAsked else { return }
        if let asking { return await asking.value } // asked while this one checked
        let question = Task { _ = await center.ask() }
        asking = question
        await question.value
        asking = nil
    }
}

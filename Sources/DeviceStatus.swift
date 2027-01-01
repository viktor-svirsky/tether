import Foundation

/// What a device's row on the main screen and its own screen say about it. Foundation only, so
/// `swift test` covers the words.
enum DeviceStatus: Equatable {
    case connected
    case notConnected
    case paused(WireGuardSetup.Pause)
    /// Its tunnel is up, but Only share through a VPN keeps it out while no VPN is on (H1), or while
    /// the VPN carries only this family. No live dot: nothing gets through.
    case keptOut(onlyFamily: Interfaces.Family?)
    /// The total limit is reached (#512). Its tunnel may be up: nothing gets through.
    case totalBlocked

    /// Paused comes first: a paused device's tunnel can still be up, but nothing gets through. A
    /// connected one is kept out while `keptOut`, see `HotspotSession.blockedWithoutVPN`. Pass
    /// `onlyFamily` (`Model.vpnOnlyFamily`) with it, so the words say which VPN is missing.
    init(_ peer: WireGuardSetup.Peer, connected: Set<String>, keptOut: Bool, onlyFamily: Interfaces.Family? = nil,
         totalBlocked: Bool = false) {
        if let pause = peer.paused {
            self = .paused(pause)
        } else if totalBlocked {
            self = .totalBlocked
        } else if !connected.contains(peer.address) {
            self = .notConnected
        } else {
            self = keptOut ? .keptOut(onlyFamily: onlyFamily) : .connected
        }
    }

    /// The row's word. A timed pause says until when (#312), as of `now`. A connected device near or
    /// over its limit says so (M2), see `LimitStanding`.
    func label(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent, locale: Locale = .current,
               standing: LimitStanding = .under) -> String {
        switch self {
        case .connected:
            switch standing {
            case .under: String(localized: "Connected", bundle: Copy.bundle)
            case .near: String(localized: "Connected, near its limit", bundle: Copy.bundle)
            case .over: String(localized: "Connected, over its limit", bundle: Copy.bundle)
            }
        case .notConnected: Copy.notConnected
        case let .paused(pause): pause.title(now: now, calendar: calendar, locale: locale)
        case let .keptOut(family): VPNText.keptOutRow(onlyFamily: family)
        case .totalBlocked: Copy.keptOutTotal
        }
    }

    var label: String { label() }

    /// The first line on its screen: the row's word, or what paused it.
    func title(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent, locale: Locale = .current) -> String {
        switch self {
        case let .paused(pause): pause.title(now: now, calendar: calendar, locale: locale)
        case .keptOut, .totalBlocked: Copy.keptOutTitle
        default: label(now: now, calendar: calendar, locale: locale)
        }
    }

    var title: String { title() }

    /// The line under the title on its screen, for a paused or kept out device only. `resets` is the
    /// day the count starts over, like "December 1", and `period` the running count, see `Format.period`.
    /// Under the total limit a pause's line would promise too much: the title says why it's paused.
    func detail(resets: String, period: Format.Period, totalBlocked: Bool = false) -> String? {
        switch self {
        case let .paused(pause): totalBlocked ? Copy.totalAlso(until: resets) : pause.detail(resets: resets, period: period)
        case let .keptOut(family): VPNText.keptOutDetail(onlyFamily: family)
        case .totalBlocked: Copy.totalReached(until: resets)
        default: nil
        }
    }
}

/// Where a device's or the proxy's use this period stands against its data limit (M2), for its row:
/// near from 90%, the rule `LimitRules` tells at, and over once it used all of it, which a device
/// does only after Resume at its limit, see `HotspotSession.overLimit`.
enum LimitStanding: Equatable {
    case under, near, over

    init(used: UInt64, limit: UInt64?) {
        guard let limit else {
            self = .under
            return
        }
        self = used >= limit ? .over : used >= limit / 10 * 9 ? .near : .under
    }
}

extension WireGuardSetup.Pause {
    /// When a timed pause ends, nil for the others.
    var until: Date? {
        if case let .until(end) = self { end } else { nil }
    }

    func title(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent, locale: Locale = .current) -> String {
        switch self {
        case .byYou: String(localized: "Paused", bundle: Copy.bundle)
        case .atLimit: String(localized: "Paused at its limit", bundle: Copy.bundle)
        case let .until(end): String(localized: "Paused until \(Format.until(end, now: now, calendar: calendar, locale: locale))", bundle: Copy.bundle)
        }
    }

    func detail(resets: String, period: Format.Period) -> String {
        switch self {
        case .byYou: String(localized: "It can't connect until you resume it.", bundle: Copy.bundle)
        case .atLimit:
            switch period {
            case .thisMonth: String(localized: "It used its data this month. It connects again on \(resets), or when you resume it.", bundle: Copy.bundle)
            case let .since(day): String(localized: "It used its data since \(day). It connects again on \(resets), or when you resume it.", bundle: Copy.bundle)
            }
        case .until: String(localized: "It connects again then, or when you resume it.", bundle: Copy.bundle)
        }
    }
}

extension WireGuardSetup.Schedule {
    /// The weekdays from the region's first day of the week.
    static func weekOrder(_ calendar: Calendar) -> [Int] {
        (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 }
    }

    /// A time of day as a date, for a picker or a formatter: on a day no clock changes on.
    static func date(_ minutes: Int, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: 2001, month: 1, day: 1, hour: minutes / 60, minute: minutes % 60)) ?? Date()
    }

    static func minutes(_ date: Date, calendar: Calendar) -> Int {
        calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
    }

    /// The day's name, like "Monday", or "Mon" when `short`.
    static func name(of weekday: Int, short: Bool = false, calendar: Calendar, locale: Locale = .current) -> String {
        var calendar = calendar
        calendar.locale = locale
        return (short ? calendar.shortStandaloneWeekdaySymbols : calendar.standaloneWeekdaySymbols)[weekday - 1]
    }

    /// "10:00 PM–7:00 AM, every day", or with the days' short names, for its row.
    func summary(calendar: Calendar = .autoupdatingCurrent, locale: Locale = .current) -> String {
        let time = { Format.time(Self.date($0, calendar: calendar), calendar: calendar, locale: locale) }
        let times = String(localized: "\(time(start))–\(time(end))", bundle: Copy.bundle, comment: "A schedule's start and end time.")
        let named = days.count == 7
            ? String(localized: "every day", bundle: Copy.bundle)
            : Self.weekOrder(calendar).filter(days.contains).map { Self.name(of: $0, short: true, calendar: calendar, locale: locale) }
                .formatted(.list(type: .and, width: .narrow).locale(locale))
        return Copy.listed(times, named)
    }
}

/// What the proxy's row on the main screen and its own screen say about it (#78), like `DeviceStatus`
/// for a device: paused, or how many connections the devices on it have open.
struct ProxyStatus: Equatable {
    /// The name it's saved under, in the usage history and its export, and in the backup's cut-off list.
    static let name = "Proxy"
    /// Its name on screen and in a limit notification.
    static var title: String { String(localized: "Proxy", bundle: Copy.bundle) }

    enum State: Equatable {
        case paused(WireGuardSetup.Pause)
        case open(Int)
        /// It doesn't listen yet: no device is on the hotspot, which iOS makes look like the hotspot off.
        case waiting
        /// It has an address to listen on and can't, so no device gets through.
        case cantListen
        /// Only share through a VPN keeps its devices out while no VPN is on (H1).
        case keptOut(onlyFamily: Interfaces.Family?)
        /// The total limit is reached (#512).
        case totalBlocked
    }

    let state: State

    /// Paused comes first, as for a device: its devices' connections are closed.
    /// Pass `onlyFamily` (`Model.vpnOnlyFamily`) with `keptOut`, as for a device.
    init(_ proxy: WireGuardSetup.Proxy, stats: ProxyStats, hotspotOn: Bool, keptOut: Bool, onlyFamily: Interfaces.Family? = nil,
         totalBlocked: Bool = false) {
        if let pause = proxy.paused {
            state = .paused(pause)
        } else if totalBlocked {
            state = .totalBlocked
        } else if !hotspotOn {
            state = .waiting
        } else if keptOut {
            state = .keptOut(onlyFamily: onlyFamily)
        } else if stats.cantListen {
            state = .cantListen
        } else {
            state = .open(stats.open)
        }
    }

    /// The row's word, short, beside the name. A timed pause says until when, as for a device.
    func label(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent, locale: Locale = .current) -> String {
        switch state {
        case let .paused(pause): DeviceStatus.paused(pause).label(now: now, calendar: calendar, locale: locale)
        case let .keptOut(family): VPNText.keptOutRow(onlyFamily: family)
        case .totalBlocked: Copy.keptOutTotal
        case .cantListen: String(localized: "Not listening", bundle: Copy.bundle)
        // Home's row says what the proxy does, not the hotspot: the status card says that.
        case .waiting: Copy.notInUse
        case .open: title(now: now, calendar: calendar, locale: locale)
        }
    }

    var label: String { label() }

    /// The first line on its screen.
    func title(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent, locale: Locale = .current) -> String {
        switch state {
        case let .paused(pause): pause.title(now: now, calendar: calendar, locale: locale)
        case .open(0): Copy.notInUse
        case let .open(n): String(localized: "\(n) connections open", bundle: Copy.bundle)
        case .waiting: Copy.waitingForDevice
        case .cantListen: String(localized: "Not listening", bundle: Copy.bundle)
        case .keptOut, .totalBlocked: Copy.keptOutTitle
        }
    }

    var title: String { title() }

    /// The icon `DeviceStatusLabel` shows: connected while a device has a connection open.
    var look: DeviceStatus {
        switch state {
        case let .paused(pause): .paused(pause)
        case let .open(n) where n > 0: .connected
        case let .keptOut(family): .keptOut(onlyFamily: family)
        case .totalBlocked: .totalBlocked
        default: .notConnected
        }
    }

    /// Why Add a device's proxy steps can't carry a page yet (H5), with the button that clears it.
    /// Opening the steps turns nothing on: the person does, with `button`.
    enum Blocked: Equatable {
        /// Off, or never turned on. It has no row under Devices.
        case off
        /// Paused on its screen, for a time or until resumed.
        case paused
        /// Paused at its data limit. Resume is on its screen, where its use shows.
        case atLimit

        var text: String {
            switch self {
            case .off: String(localized: "The proxy has no password. While it's on, any device on the hotspot can use it.", bundle: Copy.bundle)
            case .paused: String(localized: "The proxy is paused.", bundle: Copy.bundle)
            case .atLimit: String(localized: "The proxy is paused at its data limit. To use it anyway, close this, tap Proxy under Devices and tap Resume.", bundle: Copy.bundle)
            }
        }

        /// Under the total limit (#512) neither Resume would bring it back, so neither is offered
        /// nor named. Turning it on still finishes the set-up.
        func underTotal() -> (text: String, button: String?) {
            switch self {
            case .off: (text, button)
            case .paused: (text, nil)
            case .atLimit: (String(localized: "The proxy is paused at its data limit.", bundle: Copy.bundle), nil)
            }
        }

        /// `Model.setProxy(on: true)` for both: it turns the proxy on and resumes a pause by you.
        var button: String? {
            switch self {
            case .off: Copy.turnOnProxy
            case .paused: Copy.resumeProxy
            case .atLimit: nil
            }
        }
    }

    /// Nil when the proxy can carry a page: on, and not paused. Off comes first.
    static func blocked(_ proxy: WireGuardSetup.Proxy?) -> Blocked? {
        guard let proxy, proxy.on else { return .off }
        return switch proxy.paused {
        case .byYou?, .until?: .paused
        case .atLimit?: .atLimit
        case nil: nil
        }
    }

    /// A device on it has a connection open, so it counts as using Tether, see `UsingTether`.
    var inUse: Bool { look == .connected }

    /// The line under the title on its screen, while it's paused or can't listen, see `DeviceStatus.detail`.
    func detail(resets: String, period: Format.Period, totalBlocked: Bool = false) -> String? {
        if totalBlocked, case .paused = state { return Copy.totalAlso(until: resets) }
        return switch state {
        case .paused(.byYou): String(localized: "Nothing goes through it until you resume it.", bundle: Copy.bundle)
        case .paused(.until): String(localized: "It works again then, or when you resume it.", bundle: Copy.bundle)
        case .paused(.atLimit):
            switch period {
            case .thisMonth: String(localized: "It used its data this month. It works again on \(resets), or when you resume it.", bundle: Copy.bundle)
            case let .since(day): String(localized: "It used its data since \(day). It works again on \(resets), or when you resume it.", bundle: Copy.bundle)
            }
        case .cantListen: String(localized: "Devices on it can't load anything. Tether tries again by itself.", bundle: Copy.bundle)
        case let .keptOut(family): VPNText.keptOutDetail(onlyFamily: family)
        case .totalBlocked: Copy.totalReached(until: resets)
        default: nil
        }
    }
}

/// What a device types into its proxy settings (#78): the server, without brackets, and the port.
enum ProxyAddress {
    /// proxyPort in WireGuard/proxy.go.
    static let port = "8118"

    /// Where the proxy listens, IPv4 first, from Go's "ip:port" and "[ip]:port". Before it listens,
    /// 172.20.10.1, where it will: Add a device shows it as the proxy turns on.
    static func servers(_ addresses: [String]) -> [String] {
        let servers = addresses.compactMap { PeerStats.address($0) }
        return servers.isEmpty ? [Hotspot.host] : servers
    }
}

/// Who uses Tether now: the WireGuard devices connected, and the proxy while a connection is open on
/// it. The proxy's devices can't be told apart, so it's named, not counted. With none of them, the
/// paused devices (M2), or whether there's any device at all. `headline` is the status card's line
/// under Sharing, and with `nobody` it isn't Sharing, see `HomeStatus.ready`.
struct UsingTether: Equatable {
    var devices = 0
    var proxy = false
    var paused = 0
    var added = false
    var wiFi = false

    var nobody: Bool { devices == 0 && !proxy }
    var headline: String { Self.headline(devices: devices, proxy: proxy, paused: paused, added: added, wiFi: wiFi) }

    /// `paused` counts the devices paused, for any reason. `added` is true once a device or the proxy is.
    static func headline(devices: Int, proxy: Bool, paused: Int, added: Bool, wiFi: Bool = false) -> String {
        let using = switch (devices, proxy) {
        case (0, false) where paused > 0: String(localized: "\(paused) devices paused", bundle: Copy.bundle)
        case (0, false): added ? Copy.noDeviceConnected : Copy.noDeviceYet
        case (0, true): String(localized: "The proxy is in use", bundle: Copy.bundle)
        case let (n, false): String(localized: "\(n) devices connected", bundle: Copy.bundle)
        case let (n, true): String(localized: "\(n) devices connected and the proxy in use", bundle: Copy.bundle)
        }
        return wiFi ? String(localized: "Over Wi-Fi · \(using)", bundle: Copy.bundle) : using
    }
}

extension WireGuardSetup.Peer {
    /// A guest's row and screen (#525) say until when, next to its status, whatever that is.
    func guestUntil(now: Date, calendar: Calendar = .current) -> String? {
        expires.map { String(localized: "Guest until \(Format.until($0, now: now, calendar: calendar))", bundle: Copy.bundle) }
    }
}

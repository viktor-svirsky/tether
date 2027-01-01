import Foundation

// Compiled into both the app and the widget extension (Widgets/): what the widgets, the Control
// Center button and the Live Activity show. Foundation only, so `swift test` covers it.

/// Where Tether stands, as the app last wrote it into the app group for the widget extension.
struct WidgetState: Codable, Equatable {
    /// The hotspot is on and WireGuard runs.
    var sharing = false
    /// Awake: sharing, or waiting for the hotspot with the sound playing. Off after Stop, the idle
    /// stop, or once iOS may suspend it. The Control Center button shows this.
    var awake = false
    var problem: WidgetProblem?
    /// The connected devices, in the list's order.
    var connected: [Device] = []
    var vpn = false
    var blockedWithoutVPN = false
    /// The total limit is reached (#512). Optional: a state an older Tether wrote has none.
    var totalBlocked: Bool?
    /// A connection is open on the proxy, whose devices `connected` leaves out. Optional, like `totalBlocked`.
    var proxyInUse: Bool?

    /// By its id, since two devices can have the same name.
    struct Device: Codable, Equatable, Identifiable {
        var id: UUID
        var name: String
    }

    /// The names a Live Activity carries, of all the connected devices' names, in their order: as
    /// many as fit in `budget` bytes of JSON, each cut to `nameLength` characters. ActivityKit takes
    /// 4 KB of state and drops an update over that, so with many devices or long names the Live
    /// Activity would stop following. It shows a line of names, and the count of the rest.
    static func activityNames(_ names: [String], budget: Int = activityNameBytes) -> [String] {
        var kept: [String] = []
        var left = budget
        for name in names {
            let short = String(name.prefix(activityNameLength))
            // As JSON it's quoted, escaped, and followed by a comma.
            guard let size = (try? JSONEncoder().encode([short]))?.count, size - 1 <= left else { break }
            left -= size - 1
            kept.append(short)
        }
        return kept
    }

    static let activityNameBytes = 1024
    static let activityNameLength = 40

    static let key = "widget.state"
    static let aliveKey = "widget.alive"
    /// The app marks itself alive each watcher round while awake, every 15 seconds in the background.
    /// Eight rounds missed, and iOS has killed or suspended Tether without a last word (#164).
    static let staleAfter: TimeInterval = 120
    /// How often a widget looks again while Tether is awake, to notice that. Never while it's stopped.
    static let lookAgainAfter: TimeInterval = 15 * 60

    /// What the app last wrote. An awake state the app hasn't stood by for `staleAfter` reads as
    /// stopped, so a widget doesn't say Sharing for hours after iOS closed Tether, and its button
    /// offers Start.
    static func load(now: Date = Date()) -> WidgetState {
        guard SharedGroup.available else { return WidgetState(problem: .noGroup) }
        let defaults = SharedGroup.defaults
        let saved = defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode(WidgetState.self, from: $0) } ?? WidgetState()
        return saved.fresh(alive: defaults?.object(forKey: aliveKey) as? Date, now: now)
    }

    func fresh(alive: Date?, now: Date) -> WidgetState {
        guard awake || sharing else { return self }
        if let alive, Self.gap(since: alive, now: now) < Self.staleAfter { return self }
        return WidgetState() // not the VPN either: nobody has looked since
    }

    /// The time since `alive`, either way: a clock set back leaves `alive` in the future, and that
    /// counts as time gone by too, or the app would wait for the clock to catch up while widgets
    /// read its state as left behind.
    static func gap(since alive: Date, now: Date) -> TimeInterval {
        abs(now.timeIntervalSince(alive))
    }

    /// The Live Activity's headline. Waiting only while Tether waits for a device on the hotspot,
    /// not when WireGuard couldn't start.
    static func activityHeadline(sharing: Bool, count: Int, blockedWithoutVPN: Bool, totalBlocked: Bool = false, problem: WidgetProblem?, proxyInUse: Bool = false) -> String {
        if !sharing, problem != nil { return String(localized: "Not running", bundle: Copy.bundle) }
        if totalBlocked { return String(localized: "Paused, total data limit reached", bundle: Copy.bundle) }
        guard sharing else { return Copy.waitingForDevice }
        if blockedWithoutVPN { return String(localized: "No VPN, devices kept out", bundle: Copy.bundle) }
        guard count == 0 else { return String(localized: "Sharing with \(count) devices", bundle: Copy.bundle) }
        return proxyInUse ? String(localized: "Sharing", bundle: Copy.bundle) : Copy.noDeviceConnected
    }

    /// The line under it: the problem, or the names that fit (`activityNames`) and the count of the rest.
    /// Without names, the proxy that's in use, and nothing where the headline already says none is connected.
    static func activityLine(sharing: Bool, count: Int, names: [String], totalBlocked: Bool = false, problem: WidgetProblem?, proxyInUse: Bool = false, blockedWithoutVPN: Bool = false) -> String {
        if let problem { return problem.text }
        if totalBlocked { return String(localized: "Open Tether to lift it", bundle: Copy.bundle) }
        guard count > 0 else {
            if !sharing { return "" }
            if proxyInUse { return String(localized: "The proxy is in use", bundle: Copy.bundle) }
            return blockedWithoutVPN ? Copy.noDeviceConnected : ""
        }
        let more = count - names.count
        guard more > 0 else { return names.joined(separator: ", ") }
        return (names + [String(localized: "\(more) more", bundle: Copy.bundle)]).joined(separator: ", ")
    }

    /// The Dynamic Island's one line, with no dot when there's nothing after it.
    static func activityOneLine(_ headline: String, _ line: String) -> String {
        line.isEmpty ? headline : "\(headline) · \(line)"
    }

    /// Something is connected, a device or the proxy: only then the Live Activity's green.
    static func activityLive(sharing: Bool, count: Int, proxyInUse: Bool) -> Bool {
        sharing && (count > 0 || proxyInUse)
    }

    static func markAlive(_ now: Date = Date()) {
        SharedGroup.defaults?.set(now, forKey: aliveKey)
    }

    func save() {
        SharedGroup.defaults?.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    /// Something gets through: the widgets' green.
    var live: Bool {
        Self.activityLive(sharing: sharing, count: connected.count, proxyInUse: proxyInUse == true) && !blockedWithoutVPN && !pausedAtTotal
    }

    /// The proxy is in use and no device is connected, so a count of devices would say nothing is.
    var proxyOnly: Bool { sharing && connected.isEmpty && proxyInUse == true && !blockedWithoutVPN && !pausedAtTotal }

    /// In the device names' place on the medium widget when there are none, unless the title says it.
    var deviceNote: String? {
        guard sharing, connected.isEmpty, !pausedAtTotal else { return nil }
        if blockedWithoutVPN { return Copy.noDeviceConnected }
        return proxyInUse == true ? String(localized: "The proxy is in use", bundle: Copy.bundle) : nil
    }

    /// Paused by the total limit while Tether is sharing or waiting to.
    var pausedAtTotal: Bool { totalBlocked == true && (sharing || awake && problem == nil) }

    /// "Sharing with 2 devices", "No device connected", "Waiting", "Stopped".
    var title: String {
        if pausedAtTotal { return String(localized: "Paused", bundle: Copy.bundle) }
        if sharing, blockedWithoutVPN { return String(localized: "No VPN", bundle: Copy.bundle) }
        if sharing, !connected.isEmpty { return String(localized: "Sharing with \(connected.count)", bundle: Copy.bundle) }
        if sharing { return proxyInUse == true ? String(localized: "Sharing", bundle: Copy.bundle) : Copy.noDeviceConnected }
        if problem == .noGroup { return String(localized: "No data", bundle: Copy.bundle) }
        if problem != nil { return String(localized: "Not running", bundle: Copy.bundle) }
        return awake ? String(localized: "Waiting", bundle: Copy.bundle) : String(localized: "Stopped", bundle: Copy.bundle)
    }

    /// The line under the title: why it isn't running, that devices are kept out, or a VPN while one
    /// carries the internet. Nothing without one (M10): most people run none, and Only share through a
    /// VPN says "Devices kept out" when it matters. The VPN only while Tether is awake to have looked.
    var detail: String {
        if let problem, !sharing { return problem.text }
        if pausedAtTotal { return String(localized: "Total data limit reached", bundle: Copy.bundle) }
        if sharing, blockedWithoutVPN { return Copy.keptOut }
        return awake && vpn ? String(localized: "Through a VPN", bundle: Copy.bundle) : ""
    }
}

/// Why Tether doesn't share, or can't keep running, as the app stores it for the widgets and the Live
/// Activity: which one, not a sentence, so each words it in its own language.
enum WidgetProblem: Codable, Hashable {
    case keysLocked, keysUnreadable, keysUnsaved, couldNotStart, cantStay
    /// The install has no app group to read Tether's state through, see `SharedGroup.available`.
    case noGroup
    /// The number as written: in a lookup it would be grouped, "51,820".
    case portTaken(port: String)
    /// A sentence an older Tether stored, shown as it is.
    case words(String)
    /// One a newer Tether stored.
    case unknown

    var text: String {
        switch self {
        case .keysLocked: String(localized: "Tether can't read its keys yet", bundle: Copy.bundle)
        case .keysUnreadable: String(localized: "Tether can't read its saved keys", bundle: Copy.bundle)
        case .keysUnsaved: String(localized: "Tether can't save its keys", bundle: Copy.bundle)
        case .couldNotStart: String(localized: "Tether couldn't start", bundle: Copy.bundle)
        case .cantStay: String(localized: "Tether couldn't keep running in the background. Open it once.", bundle: Copy.bundle)
        case .noGroup: String(localized: "This install was signed without Tether's app group, so widgets can't see it.", bundle: Copy.bundle)
        case let .portTaken(port): String(localized: "Port \(port) is taken", bundle: Copy.bundle)
        case let .words(words): words
        case .unknown: String(localized: "Open Tether to check", bundle: Copy.bundle)
        }
    }

    private enum CodingKeys: String, CodingKey { case name = "is", port }

    init(from decoder: Decoder) throws {
        if let words = try? decoder.singleValueContainer().decode(String.self) {
            self = .words(words)
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self = switch try c.decode(String.self, forKey: .name) {
        case "keysLocked": .keysLocked
        case "keysUnreadable": .keysUnreadable
        case "keysUnsaved": .keysUnsaved
        case "couldNotStart": .couldNotStart
        case "cantStay": .cantStay
        case "noGroup": .noGroup
        case "portTaken": .portTaken(port: try c.decode(String.self, forKey: .port))
        default: .unknown
        }
    }

    func encode(to encoder: Encoder) throws {
        if case let .words(words) = self {
            var c = encoder.singleValueContainer()
            try c.encode(words)
            return
        }
        var c = encoder.container(keyedBy: CodingKeys.self)
        let name = switch self {
        case .keysLocked: "keysLocked"
        case .keysUnreadable: "keysUnreadable"
        case .keysUnsaved: "keysUnsaved"
        case .couldNotStart: "couldNotStart"
        case .cantStay: "cantStay"
        case .noGroup: "noGroup"
        case .portTaken: "portTaken"
        case .words, .unknown: "unknown"
        }
        try c.encode(name, forKey: .name)
        if case let .portTaken(port) = self { try c.encode(port, forKey: .port) }
    }
}

enum SharedGroup {
    /// The group a build asks for, group.<the app's bundle ID>, from TetherAppGroup in its Info.plist
    /// (project.yml), so a build under another team's bundle ID has its own.
    static func requested(_ info: [String: Any]?) -> String {
        info?["TetherAppGroup"] as? String ?? "group.com.vsvirskyi.phoneshare"
    }

    /// SideStore and AltStore give an app group a name of the signer's own, and list the new names
    /// under ALTAppGroups in the app's Info.plist. The extension looks in its app's too.
    /// Read once: it can't change while the process runs.
    static let id: String = {
        let app = Bundle.main.bundleURL.pathExtension == "appex"
            ? Bundle(url: Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()) : Bundle.main
        return group(in: [Bundle.main, app].compactMap { $0?.infoDictionary })
    }()

    /// The group for these Info.plists, the bundle's own first: the first name under ALTAppGroups in
    /// the first that lists one, or else the bundle's own TetherAppGroup.
    static func group(in infos: [[String: Any]]) -> String {
        for info in infos {
            if let groups = info["ALTAppGroups"] as? [String], let first = groups.first { return first }
        }
        return requested(infos.first)
    }

    /// The signature really carries the group. Without it `UserDefaults(suiteName:)` still gives a
    /// store, but each process its own, so the widgets would say Stopped for ever: a signer that
    /// drops the entitlement (some do, with their own profile) is told apart by the container.
    static let available = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) != nil

    /// The group's store, and none without the group: the store a suite name opens then is the
    /// process's own, which isn't what the privacy manifests give a reason for (#429).
    /// UserDefaults is thread-safe (Apple documents it so), but the SDK doesn't mark it Sendable.
    nonisolated(unsafe) static let defaults = available ? UserDefaults(suiteName: id) : nil
}

import CryptoKit
import Foundation
import Security

/// Where Tether listens on a hotspot that gives devices IPv4, see `Interfaces.hotspotAddress`.
enum Hotspot {
    static let host = "172.20.10.1"

    /// host as it goes before a port: an IPv6 address in brackets.
    static func withPort(_ host: String, _ port: UInt16) -> String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}

/// The WireGuard way in: each device gets its own key and an address inside the tunnel, and
/// imports a config that points at the hotspot. WireGuardServer.swift runs the server side.
/// Foundation only, so `swift test` covers it.
struct WireGuardSetup: Codable, Equatable {
    static let port: UInt16 = 51820
    /// The same as MTU in WireGuard/server.go.
    static let mtu = 1420
    static let subnet = "10.7.0."

    /// A device as the server knows it. No private key: the device has its own copy, and the
    /// server only needs the public one. Older versions saved one here, and decoding drops it.
    /// It's saved as an empty `privateKey` all the same, since older versions can't decode a
    /// device without one, and an older release can be installed over this one.
    struct Peer: Codable, Hashable, Identifiable {
        var id = UUID()
        var name: String
        var publicKey: Data
        var address: String
        /// Where its config points: the hotspot address Tether listened on when the device got its
        /// config, or when it last connected. Nil for a device saved before Tether kept it, until it
        /// connects. See `HotspotSession.needsNewConfig`.
        var host: String?
        /// What `host` said for the hotspot, kept while it has a Wi-Fi network's address instead. A
        /// release before it, installed over this one, drops it.
        var hotspotHost: String?
        /// Why it can't connect until it's resumed, nil when it can. It stays on the server, so its
        /// tunnel stays up, but the server lets none of its traffic through. A setup saved before
        /// there was pausing has none. A release before it, installed over this one, drops it, and the
        /// device connects again there.
        var paused: Pause?
        /// Its data limit per month in bytes, both ways, see `DataLimit`. Nil for none. A release
        /// before it, installed over this one, drops it.
        var limit: UInt64?
        /// When it pauses itself (#347), nil for never. A release before it, installed over this one,
        /// drops it, and `applied` too.
        var schedule: Schedule?
        /// The window of `schedule` it has followed, see `Scheduled.applySchedule`. Nil outside one.
        var applied: Applied?
        /// A guest's device (#525): removed for good at this time, see `HotspotSession.expireGuests`. Nil
        /// stays until it's removed. A release before it, installed over this one, drops it.
        var expires: Date?

        /// Where its config pointed on the hotspot: the iPhone's name, its IPv6 address there or
        /// `Hotspot.host`. Nil when it was never there.
        var onHotspot: String? {
            hotspotHost ?? host.flatMap { Self.worksOnHotspot($0) ? $0 : nil }
        }

        /// Its config points at `new`. An address the hotspot doesn't have, a Wi-Fi network's, leaves
        /// what it had for the hotspot to put back. `overWiFi` says it was reached there, since a
        /// Wi-Fi network can give the iPhone the hotspot's own address.
        mutating func point(at new: String, overWiFi: Bool = false) {
            hotspotHost = Self.worksOnHotspot(new) && !(overWiFi && !HostName.isName(new)) ? nil : onHotspot
            host = new
        }

        private static func worksOnHotspot(_ host: String) -> Bool {
            HostName.isName(host) || host.contains(":") || host == Hotspot.host
        }

        fileprivate enum SavedKeys: String, CodingKey { case id, name, privateKey, publicKey, address, host, hotspotHost, paused, limit, schedule, applied, expires }

        func encode(to encoder: Encoder) throws {
            try encode(to: encoder, privateKey: Data())
        }

        /// With the ready device's key, or an empty one for everyone else.
        fileprivate func encode(to encoder: Encoder, privateKey: Data) throws {
            var container = encoder.container(keyedBy: SavedKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(privateKey, forKey: .privateKey)
            try container.encode(publicKey, forKey: .publicKey)
            try container.encode(address, forKey: .address)
            try container.encodeIfPresent(host, forKey: .host)
            try container.encodeIfPresent(hotspotHost, forKey: .hotspotHost)
            try container.encodeIfPresent(paused, forKey: .paused)
            try container.encodeIfPresent(limit, forKey: .limit)
            try container.encodeIfPresent(schedule, forKey: .schedule)
            try container.encodeIfPresent(applied, forKey: .applied)
            try container.encodeIfPresent(expires?.timeIntervalSince1970, forKey: .expires)
        }
    }

    /// Why a device is paused, saved as `{"why": "you"}`, `{"why": "limit"}` or `{"why": "until",
    /// "at": <seconds since 1970>}`. Each reason has its own words, see `DeviceStatus`. A reason this
    /// version doesn't know, from a newer one, reads as paused by you, so the device stays paused and
    /// can be resumed here. Saved again, it's saved as that.
    enum Pause: Codable, Hashable {
        /// Paused on its screen, until it's resumed there.
        case byYou
        /// It used its data limit for the month, see `Peer.limit`. It connects again when the count
        /// starts over, or when it's resumed. An older release reads it as paused by you.
        case atLimit
        /// Paused on its screen for a set time (#312): the first watcher round at or after this
        /// resumes it, see `HotspotSession.checkLimits`. An older release reads it as paused by you.
        case until(Date)

        /// Paused by the person, for a time or until resumed: what turning the proxy on again resumes.
        var byPerson: Bool { self != .atLimit }

        private enum CodingKeys: String, CodingKey { case why, at }

        /// Whatever was saved, so a newer version's shape never makes the setup unreadable.
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            switch try? container?.decode(String.self, forKey: .why) {
            case "limit": self = .atLimit
            case "until":
                // Without its end it can't resume by itself, so it waits to be resumed.
                self = (try? container?.decode(Double.self, forKey: .at)).map { .until(Date(timeIntervalSince1970: $0)) } ?? .byYou
            default: self = .byYou
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .byYou: try container.encode("you", forKey: .why)
            case .atLimit: try container.encode("limit", forKey: .why)
            case let .until(end):
                try container.encode("until", forKey: .why)
                try container.encode(end.timeIntervalSince1970, forKey: .at)
            }
        }
    }

    /// When a device or the proxy pauses itself (#347): a window that starts on each of `days`, from
    /// `start` to `end`, in the iPhone's time zone. One whose end is before its start runs past
    /// midnight. A scheduled pause is `.until` the window's end, which everything that reads a pause
    /// knows already.
    struct Schedule: Codable, Hashable {
        /// The `Calendar` weekdays a window starts on, 1 for Sunday to 7.
        var days: Set<Int>
        /// Minutes after midnight.
        var start: Int
        var end: Int

        init(days: Set<Int>, start: Int, end: Int) {
            self.days = days
            self.start = start
            self.end = end
        }

        /// Some days, and two different times of day.
        var isValid: Bool {
            !days.isEmpty && days.isSubset(of: 1...7) && (0..<24 * 60).contains(start) && (0..<24 * 60).contains(end) && start != end
        }

        /// The window that holds at `date`, from its start to just before its end, nil outside every
        /// one. A time the clock skips moves forward, and one it has twice is the first.
        func window(at date: Date, calendar: Calendar) -> DateInterval? {
            guard isValid else { return nil }
            // The one that started yesterday may run past midnight into today.
            for offset in [-1, 0] {
                guard let day = calendar.date(byAdding: .day, value: offset, to: date),
                      days.contains(calendar.component(.weekday, from: day)),
                      let endDay = end > start ? day : calendar.date(byAdding: .day, value: 1, to: day),
                      let from = calendar.date(bySettingHour: start / 60, minute: start % 60, second: 0, of: day),
                      let to = calendar.date(bySettingHour: end / 60, minute: end % 60, second: 0, of: endDay),
                      from <= date, date < to else { continue }
                return DateInterval(start: from, end: to)
            }
            return nil
        }

        /// Whatever was saved, so a newer version's shape never makes the setup unreadable: one this
        /// version can't read has no days, and never holds.
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            let from = try? container?.decode(Int.self, forKey: .start)
            let to = try? container?.decode(Int.self, forKey: .end)
            // With either time unread there's no schedule, not one from or to midnight.
            days = from == nil || to == nil ? [] : (try? container?.decode(Set<Int>.self, forKey: .days)) ?? []
            start = from ?? 0
            end = to ?? 0
        }
    }

    /// What a schedule has done in the window it holds in, saved with the pause.
    struct Applied: Codable, Hashable {
        /// The window's end.
        var end: Date
        /// The `.until(end)` it's paused with is the schedule's, to lift with it. False once the person
        /// pauses or resumes it, and when it was already paused for longer.
        var owns: Bool
        /// The end of the person's own timed pause that the window made longer.
        var manual: Date?
        /// The person paused or resumed it in this window, so it isn't paused by the schedule again.
        /// Without that, a window pauses it once whatever else held it is gone, like its limit.
        var overridden = false

        init(end: Date, owns: Bool, manual: Date? = nil) {
            self.end = end
            self.owns = owns
            self.manual = manual
        }

        /// As lenient as `Schedule`: unreadable, it's a window long over that owns nothing.
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            end = (try? container?.decode(Date.self, forKey: .end)) ?? .distantPast
            owns = (try? container?.decode(Bool.self, forKey: .owns)) ?? false
            manual = try? container?.decode(Date.self, forKey: .manual)
            overridden = (try? container?.decode(Bool.self, forKey: .overridden)) ?? false
        }
    }

    /// How long Pause on a device's screen pauses it for (#312).
    enum PauseLength: CaseIterable {
        case halfHour, hour, untilTomorrow, untilResumed

        var title: String {
            switch self {
            case .halfHour: String(localized: "For 30 minutes", bundle: Copy.bundle)
            case .hour: String(localized: "For 1 hour", bundle: Copy.bundle)
            case .untilTomorrow: String(localized: "Until tomorrow", bundle: Copy.bundle)
            case .untilResumed: Copy.untilResumed
            }
        }

        /// The pause it makes from `now`. Until tomorrow ends at 6:00 the next morning.
        func pause(from now: Date, calendar: Calendar) -> Pause {
            switch self {
            case .halfHour: .until(now.addingTimeInterval(30 * 60))
            case .hour: .until(now.addingTimeInterval(60 * 60))
            case .untilTomorrow: Self.tomorrowMorning(after: now, calendar: calendar).map { .until($0) } ?? .byYou
            case .untilResumed: .byYou
            }
        }

        static func tomorrowMorning(after now: Date, calendar: Calendar) -> Date? {
            calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))
                .flatMap { calendar.date(bySettingHour: 6, minute: 0, second: 0, of: $0) }
        }
    }

    /// How long Keep this device keeps a device (#525): a guest's is removed for good at its end.
    enum KeepLength: CaseIterable {
        case always, hour, untilTomorrow

        var title: String {
            switch self {
            case .always: String(localized: "Always", bundle: Copy.bundle)
            case .hour: PauseLength.hour.title
            case .untilTomorrow: PauseLength.untilTomorrow.title
            }
        }

        /// In the menu, Until tomorrow says when that is.
        func menuTitle(from now: Date, calendar: Calendar) -> String {
            guard self == .untilTomorrow, let end = expires(from: now, calendar: calendar) else { return title }
            return String(localized: "Until \(Format.until(end, now: now, calendar: calendar))", bundle: Copy.bundle)
        }

        /// When it's removed, nil for never. Until tomorrow ends when a pause's does.
        func expires(from now: Date, calendar: Calendar) -> Date? {
            let hour = now.addingTimeInterval(60 * 60)
            return switch self {
            case .always: nil
            case .hour: hour
            // An hour, never always, should the calendar not find the morning.
            case .untilTomorrow: PauseLength.tomorrowMorning(after: now, calendar: calendar) ?? hour
            }
        }
    }

    /// The device behind the QR code, the only one whose private key Tether keeps: the code is its
    /// config. Saved flat, like a peer with its `privateKey`, the way older versions saved it.
    @dynamicMemberLookup
    struct Ready: Codable, Hashable {
        var peer: Peer
        var privateKey: Data

        subscript<T>(dynamicMember path: WritableKeyPath<Peer, T>) -> T {
            get { peer[keyPath: path] }
            set { peer[keyPath: path] = newValue }
        }

        init(peer: Peer, privateKey: Data) {
            self.peer = peer
            self.privateKey = privateKey
        }

        private enum CodingKeys: String, CodingKey { case privateKey }

        init(from decoder: Decoder) throws {
            peer = try Peer(from: decoder)
            privateKey = try decoder.container(keyedBy: CodingKeys.self).decode(Data.self, forKey: .privateKey)
        }

        func encode(to encoder: Encoder) throws {
            try peer.encode(to: encoder, privateKey: privateKey)
        }
    }

    /// The HTTP proxy, for devices without WireGuard (#78), see WireGuard/proxy.go. One device for all
    /// its clients: paused, limited and counted by its id like a device. Kept once turned on, so its
    /// count and limit stay when it's turned off. Saved here so a pause or limit holds after a
    /// relaunch. A release before it, installed over this one, drops it.
    struct Proxy: Codable, Hashable {
        var id = UUID()
        var on = true
        var paused: Pause?
        var limit: UInt64?
        var schedule: Schedule?
        var applied: Applied?
    }

    var serverPrivateKey: Data
    /// The devices someone has used, in the order they first connected.
    var peers: [Peer]
    /// Nil until it's first turned on, and in a setup saved before there was one.
    var proxy: Proxy?
    /// The device behind the QR code in the Add a device sheet: a key nobody has used yet. The server lets
    /// it in while Add a device is open (see `AddWindow`), and the first time it
    /// connects it joins `peers`, without its private key, and a new one takes its place. Nil only in a
    /// setup saved before there was one, or with all 253 addresses taken.
    var ready: Ready?
    /// The limit per month in bytes on everything through Tether, devices and proxy (#512), see
    /// `HotspotSession.totalBlocked`. Nil for none. A release before it, installed over this one,
    /// drops it.
    var totalLimit: UInt64?
    /// A restore saved here whose settings and usage may not be yet (#388), see `PendingRestore`. Nil
    /// almost always. A release before it, installed over this one, drops it: a restore cut off
    /// before then keeps the settings it had.
    var pendingRestore: PendingRestore?
    /// Guests removed because their time was up (#525), the newest 100, so a restore can't bring one
    /// back: by its key, and by its id for a backup from before it got a new config. A release before
    /// it, installed over this one, drops them.
    var expiredGuests: [ExpiredGuest]?

    /// Guests removed because their time was up (#525), for Home's note until Got it. Here, so it's
    /// saved with their removal, and in the Keychain since it names a device. No backup has it.
    struct GuestNote: Codable, Equatable {
        /// The guest's name, nil when several ended together.
        var name: String?
        var count: Int
        /// When the time was up, the latest of several.
        var at: Date
    }

    /// The latest of them, until Got it. A release before it, installed over this one, drops it.
    var guestNote: GuestNote?

    struct ExpiredGuest: Codable, Equatable {
        var id: UUID
        var publicKey: Data
    }

    /// What a restore (#372) changes outside the setup: the settings, in UserDefaults, and the marks
    /// of a limit it changed, in the usage. The Keychain and UserDefaults can't be written together,
    /// so this is saved in the same Keychain item as the restored setup: one is never there without
    /// the other. Every later save keeps it, until `HotspotSession` has finished the restore and
    /// clears it, see `checkPendingRestore`.
    struct PendingRestore: Codable, Equatable {
        /// Where `HotspotSession` notes, in UserDefaults, the id of the restore it finished.
        static let appliedKey = "backup.restoreApplied"

        var id = UUID()
        /// When it was saved: a reset day in `settings` counts from then, also when it's finished at a
        /// later launch, which may be past a reset.
        var restoredAt: Date
        /// Where it was saved: the reset day counts from the day it was there, also when it's finished
        /// in another time zone. Nil goes by the time zone of the launch that finishes it.
        var timeZone: TimeZone?
        /// As `TetherBackup.Settings.saved` gives them. Nil leaves the settings as they are.
        var settings: TetherBackup.Settings?
        /// The devices, and the proxy, whose limit the restore changed: a resume over the old one, or
        /// its notice, doesn't hold for the new one.
        var clearMarks: [UUID] = []
        /// The devices it brought back that weren't here: one removed here starts at zero, as it does
        /// in the usage the restore saves, not with the count from before the removal, which may
        /// still be on disk when the restore is cut off.
        var clearUsage: [UUID] = []
        /// The restore changed the total limit: what was lifted or told for the old one goes.
        var clearTotalMarks = false
    }

    /// Everyone the server can let in: the devices, and whoever scans the QR code next.
    var serverPeers: [Peer] { peers + (ready.map { [$0.peer] } ?? []) }

    var serverPublicKey: Data { Self.publicKey(of: serverPrivateKey) }

    static func new() -> WireGuardSetup {
        WireGuardSetup(serverPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation, peers: [])
    }

    static func publicKey(of privateKey: Data) -> Data {
        (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey))?.publicKey.rawRepresentation ?? Data()
    }

    /// Lists a device with a new key and the lowest free address, as if it had used the QR code, so
    /// its private key isn't kept. Nil when all 253 addresses are taken. For demos and tests.
    mutating func addPeer(name: String, host: String? = nil) -> Peer? {
        guard var peer = newReady()?.peer else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        peer.name = trimmed.isEmpty ? freeName("Device") : trimmed
        peer.host = host
        peers.append(peer)
        return peer
    }

    /// Makes the ready device when there is none. It keeps its key until someone uses it.
    mutating func prepareReady() {
        if ready == nil { ready = newReady() }
    }

    /// The ready device connected for the first time from `address`, or its config was downloaded
    /// from the page, pointing at `host`: it's listed from now on, without its private key, and a new
    /// one is ready for the next device. False when `address` isn't the ready device's.
    ///
    /// With `replacing`, a listed device gets a new config (M1): the code's key and address take that
    /// device's place in the list, and it keeps its id, name, limit, pause and guest time, so its data
    /// count and history stay. Its old key is gone in the same change, so the old config never connects
    /// again. False too when that device was removed meanwhile: as a new device, the code of a guest
    /// whose time was up (#525) would stay for good.
    mutating func claimReady(address: String, host: String, replacing: Peer.ID? = nil, overWiFi: Bool = false) -> Bool {
        guard var peer = ready?.peer, peer.address == address,
              replacing == nil || peers.contains(where: { $0.id == replacing }) else { return false }
        peer.hotspotHost = peers.first { $0.id == replacing }?.onHotspot // a new config keeps it
        peer.point(at: host, overWiFi: overWiFi)
        var freed: String?
        if let i = peers.firstIndex(where: { $0.id == replacing }) {
            let old = peers[i]
            freed = old.address
            peer.id = old.id
            peer.name = old.name
            peer.limit = old.limit
            peer.paused = old.paused
            peer.schedule = old.schedule
            peer.applied = old.applied
            peer.expires = old.expires
            peers[i] = peer
        } else {
            peer.name = freeName("Device")
            peers.append(peer)
        }
        // Not at the address the old config had: the server still carries what it counted there
        // until that address leaves its list, and a new device would start with those bytes. On a
        // full subnet there's none until it has left, see `HotspotSession.wireGuardPeersChanged`.
        ready = newReady(skipping: freed)
        return true
    }

    /// A new key at the lowest address nobody has, the ready device included, nor `skipping`. Unnamed.
    private func newReady(skipping: String? = nil) -> Ready? {
        let used = Set(serverPeers.map(\.address) + [skipping].compactMap { $0 })
        guard let host = (2...254).first(where: { !used.contains(Self.subnet + String($0)) }) else { return nil }
        let key = Curve25519.KeyAgreement.PrivateKey()
        return Ready(peer: Peer(name: "", publicKey: key.publicKey.rawRepresentation, address: Self.subnet + String(host)),
                     privateKey: key.rawRepresentation)
    }

    mutating func removePeer(_ id: Peer.ID) {
        peers.removeAll { $0.id == id }
    }

    /// Takes out the guests whose time is up (#525), and remembers them for a restore.
    mutating func removeGuests(_ ids: Set<Peer.ID>) {
        remember(peers.filter { ids.contains($0.id) }.map { ExpiredGuest(id: $0.id, publicKey: $0.publicKey) })
        peers.removeAll { ids.contains($0.id) }
    }

    /// One known by its id or its key keeps its place: a restore takes either, see
    /// `TetherBackup.restoring`, and a second entry would push another guest out.
    mutating func remember(_ guests: [ExpiredGuest]) {
        let known = expiredGuests ?? []
        let new = guests.filter { guest in !known.contains { $0.id == guest.id || $0.publicKey == guest.publicKey } }
        guard !new.isEmpty else { return }
        expiredGuests = Array((known + new).suffix(100))
    }

    /// See `Peer.expires`. Only a listed device can be a guest.
    mutating func keepPeer(_ id: Peer.ID, until expires: Date?) {
        guard let i = peers.firstIndex(where: { $0.id == id }) else { return }
        peers[i].expires = expires
    }

    /// Pauses the device or the proxy, or resumes it with nil, see `Peer.paused`: by the person, so
    /// its schedule no longer has a pause of its own to lift, see `Applied.owns`.
    mutating func pausePeer(_ id: Peer.ID, _ pause: Pause?) {
        setPause(id, pause)
        if proxy?.id == id { proxy?.applied?.override() }
        if let i = peers.firstIndex(where: { $0.id == id }) { peers[i].applied?.override() }
    }

    /// The pause alone, for what comes and goes by itself, see `HotspotSession.checkLimits`.
    mutating func setPause(_ id: Peer.ID, _ pause: Pause?) {
        if proxy?.id == id { proxy?.paused = pause }
        guard let i = peers.firstIndex(where: { $0.id == id }) else { return }
        peers[i].paused = pause
    }

    /// When the device or the proxy pauses itself, or nil for never, see `Peer.schedule`. What the
    /// old one paused is lifted by `dropSchedules`.
    mutating func setSchedule(_ id: Peer.ID, _ schedule: Schedule?) {
        if proxy?.id == id { proxy?.schedule = schedule }
        guard let i = peers.firstIndex(where: { $0.id == id }) else { return }
        peers[i].schedule = schedule
    }

    /// Lets go of each window that's over or that its schedule no longer has.
    mutating func dropSchedules(at now: Date, calendar: Calendar) {
        for i in peers.indices { peers[i].dropSchedule(at: now, calendar: calendar) }
        proxy?.dropSchedule(at: now, calendar: calendar)
    }

    /// The schedule of the device or the proxy brought up to `now`, before the person's pause or
    /// resume of it: in a window nothing has read yet, that still counts for this window. Only its
    /// own, since the others' wait for the round that also counts their limits.
    mutating func followSchedule(of id: Peer.ID, at now: Date, calendar: Calendar) {
        if proxy?.id == id {
            proxy?.dropSchedule(at: now, calendar: calendar)
            _ = proxy?.applySchedule(at: now, calendar: calendar)
        }
        guard let i = peers.firstIndex(where: { $0.id == id }) else { return }
        peers[i].dropSchedule(at: now, calendar: calendar)
        _ = peers[i].applySchedule(at: now, calendar: calendar)
    }

    /// Follows each window that holds at `now` and isn't followed yet. True when that paused any.
    mutating func applySchedules(at now: Date, calendar: Calendar) -> Bool {
        var paused = false
        for i in peers.indices { paused = peers[i].applySchedule(at: now, calendar: calendar) || paused }
        return proxy?.applySchedule(at: now, calendar: calendar) == true || paused
    }

    /// Pauses whatever a window holds for that isn't saved as followed: what the server gets, so
    /// nothing gets through before that pause is saved, or while it can't be.
    mutating func holdSchedules(at now: Date, calendar: Calendar) {
        for i in peers.indices { peers[i].holdSchedule(at: now, calendar: calendar) }
        proxy?.holdSchedule(at: now, calendar: calendar)
    }

    /// Its data limit per month in bytes, or nil for none, see `Peer.limit`. The proxy's too.
    mutating func limitPeer(_ id: Peer.ID, _ limit: UInt64?) {
        if proxy?.id == id { proxy?.limit = limit }
        guard let i = peers.firstIndex(where: { $0.id == id }) else { return }
        peers[i].limit = limit
    }

    /// Why the device or the proxy with this id is paused, nil when it isn't or there's none.
    func pause(of id: Peer.ID) -> Pause? {
        proxy?.id == id ? proxy?.paused : peers.first { $0.id == id }?.paused
    }

    /// The data limit of the device or the proxy with this id, nil for none.
    func limit(of id: Peer.ID) -> UInt64? {
        proxy?.id == id ? proxy?.limit : peers.first { $0.id == id }?.limit
    }

    /// Turns the proxy on, the first time with a new id, or off. On again lets it carry: a pause by
    /// you would leave Add a device waiting for a page that can't load. One at its limit stays paused,
    /// and so does a paused one without `resume`.
    mutating func turnProxy(on: Bool, resume: Bool = true) {
        guard on else {
            proxy?.on = false
            return
        }
        var next = proxy ?? Proxy()
        // Turned on anew, a window of its schedule that holds pauses it again (#347). Already on,
        // this is a resume. A schedule's own pause that stays has to stay its own, to go with it.
        let kept = next.applied.map { !resume && $0.owns && next.paused == .until($0.end) } ?? false
        if proxy?.on != true, !kept { next.applied = nil }
        next.on = true
        if resume, next.paused?.byPerson == true {
            next.paused = nil
            next.applied?.override()
        }
        proxy = next
    }

    /// The devices at these tunnel addresses reach Tether at `host`, see `Peer.host`.
    mutating func pointPeers(_ addresses: Set<String>, at host: String, overWiFi: Bool = false) {
        for i in peers.indices where addresses.contains(peers[i].address) { peers[i].point(at: host, overWiFi: overWiFi) }
    }

    /// "Device", then "Device 2", "Device 3", skipping names already taken.
    private func freeName(_ base: String) -> String {
        guard peers.contains(where: { $0.name == base }) else { return base }
        var number = 2
        while peers.contains(where: { $0.name == "\(base) \(number)" }) { number += 1 }
        return "\(base) \(number)"
    }

    /// A blank name leaves the old one. A long one is cut, see `DeviceName.saved`.
    mutating func renamePeer(_ id: Peer.ID, to name: String) {
        let trimmed = DeviceName.saved(name)
        guard !trimmed.isEmpty, let i = peers.firstIndex(where: { $0.id == id }) else { return }
        peers[i].name = trimmed
    }

    /// What the next device imports, as a QR code or a .conf file. Only the ready device has one,
    /// since only its private key is kept. All traffic goes into the tunnel, IPv6 too, so nothing
    /// slips past Tether onto the hotspot directly. Lookups go to Tether, which asks the server picked
    /// in Settings, see `DNSChoice`. `fallback`: the IPv6 address a config that names the iPhone also
    /// carries, as a comment, for a device that can't look .local names up (#65).
    func clientConfig(for ready: Ready, host: String = Hotspot.host, fallback: String? = nil) -> String {
        let alternative = fallback.map { "# Where .local names don't work: Endpoint = \(Hotspot.withPort($0, Self.port))\n" } ?? ""
        return """
        [Interface]
        PrivateKey = \(ready.privateKey.base64EncodedString())
        Address = \(ready.address)/32
        DNS = \(DNSChoice.tetherServer)
        MTU = \(Self.mtu)

        [Peer]
        PublicKey = \(serverPublicKey.base64EncodedString())
        \(alternative)Endpoint = \(Hotspot.withPort(host, Self.port))
        AllowedIPs = 0.0.0.0/0, ::/0
        PersistentKeepalive = 25

        """
    }

    /// What the QR code holds: the config without its comment lines. The fallback address is for a
    /// Linux laptop or a router, which get the file, never for a phone that scans; and each comment
    /// line makes the code denser, which WireGuard for Android's scanner already struggles with.
    static func qrText(_ config: String) -> String {
        config.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("#") }.joined(separator: "\n")
    }

    /// WireGuard names the tunnel after the file, so keep it to letters, digits and dashes, and to 15
    /// characters: a Linux interface name can't be longer, and wg-quick and WireGuard for Android refuse
    /// one that is. A long name loses its dashes, then letters before its last number, which keeps
    /// "Device 10", "Device 100" and "Device 101" apart.
    static func fileName(for name: String) -> String {
        // ASCII only: wg-quick takes [a-zA-Z0-9_=+.-], and a Cyrillic or accented letter isn't in it.
        let ascii = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let parts = name.components(separatedBy: ascii.inverted).filter { !$0.isEmpty }
        var tunnel = (["Tether"] + parts).joined(separator: "-")
        if tunnel.count > 15 {
            let joined = parts.joined()
            let number = String(joined.reversed().prefix { $0.isNumber }.reversed()).suffix(8)
            let room = 8 - number.count // "Tether-" takes 7 of the 15
            tunnel = "Tether-" + joined.dropLast(number.count).prefix(room) + number
        }
        return tunnel + ".conf"
    }
}

extension WireGuardSetup.Applied {
    /// The person paused or resumed it: the pause is theirs now.
    mutating func override() {
        owns = false
        overridden = true
    }
}

/// A device or the proxy, as its schedule pauses it (#347).
protocol Scheduled {
    var paused: WireGuardSetup.Pause? { get set }
    var schedule: WireGuardSetup.Schedule? { get }
    var applied: WireGuardSetup.Applied? { get set }
}

extension WireGuardSetup.Peer: Scheduled {}
extension WireGuardSetup.Proxy: Scheduled {}

extension Scheduled {
    /// Lets go of the followed window once it's over, or isn't one the schedule has any more. A pause
    /// that's still the schedule's goes with it, back to the person's own timed pause while that lasts.
    mutating func dropSchedule(at now: Date, calendar: Calendar) {
        guard let applied, schedule?.window(at: now, calendar: calendar)?.end != applied.end else { return }
        if applied.owns, paused == .until(applied.end) {
            paused = applied.manual.flatMap { $0 > now ? .until($0) : nil }
        }
        self.applied = nil
    }

    /// Pauses it for the window that holds at `now`. A pause until resumed, at the limit, or to the
    /// window's end or later stays as it is, and once that goes the window pauses it, unless the
    /// person's own pause or resume in it says otherwise, until the next one. True when it paused.
    mutating func applySchedule(at now: Date, calendar: Calendar) -> Bool {
        guard let end = schedule?.window(at: now, calendar: calendar)?.end else { return false }
        if let applied { // this window's: `dropSchedule` let go of any other
            guard paused == nil, !applied.overridden else { return false }
            paused = .until(end)
            self.applied?.owns = true
            return true
        }
        var new = WireGuardSetup.Applied(end: end, owns: false)
        switch paused {
        case nil: new.owns = true
        case .until(let own)? where own < end: (new.owns, new.manual) = (true, own)
        default: break
        }
        if new.owns { paused = .until(end) }
        applied = new
        return new.owns
    }

    /// See `WireGuardSetup.holdSchedules`.
    mutating func holdSchedule(at now: Date, calendar: Calendar) {
        guard paused == nil, let end = schedule?.window(at: now, calendar: calendar)?.end,
              end != applied?.end || applied?.overridden == false else { return }
        paused = .until(end)
    }
}

extension WireGuardSetup {
    /// As synthesized, except that a `pendingRestore` this version can't decode is dropped rather than
    /// the whole setup (#388): unreadable, its devices would need Start over. In an extension, so the
    /// memberwise init stays.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        serverPrivateKey = try container.decode(Data.self, forKey: .serverPrivateKey)
        peers = try container.decode([Peer].self, forKey: .peers)
        proxy = try container.decodeIfPresent(Proxy.self, forKey: .proxy)
        ready = try container.decodeIfPresent(Ready.self, forKey: .ready)
        totalLimit = try container.decodeIfPresent(UInt64.self, forKey: .totalLimit)
        pendingRestore = try? container.decodeIfPresent(PendingRestore.self, forKey: .pendingRestore)
        expiredGuests = try? container.decodeIfPresent([ExpiredGuest].self, forKey: .expiredGuests)
        guestNote = try? container.decodeIfPresent(GuestNote.self, forKey: .guestNote)
    }
}

extension WireGuardSetup.Peer {
    /// As synthesized, except for `expires`, saved in seconds since 1970 like a pause's end. One that
    /// can't be read mustn't keep a guest on for good, nor make the setup unreadable: the device is
    /// paused until the person resumes it. In an extension, so the memberwise init stays.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: SavedKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        publicKey = try container.decode(Data.self, forKey: .publicKey)
        address = try container.decode(String.self, forKey: .address)
        host = try container.decodeIfPresent(String.self, forKey: .host)
        hotspotHost = try container.decodeIfPresent(String.self, forKey: .hotspotHost)
        paused = try container.decodeIfPresent(WireGuardSetup.Pause.self, forKey: .paused)
        limit = try container.decodeIfPresent(UInt64.self, forKey: .limit)
        schedule = try container.decodeIfPresent(WireGuardSetup.Schedule.self, forKey: .schedule)
        applied = try container.decodeIfPresent(WireGuardSetup.Applied.self, forKey: .applied)
        if container.contains(.expires), (try? container.decodeNil(forKey: .expires)) != true {
            if let at = try? container.decode(Double.self, forKey: .expires) {
                expires = Date(timeIntervalSince1970: at)
            } else {
                paused = .byYou
            }
        }
    }
}

extension WireGuardSetup.PendingRestore {
    /// As synthesized, except that `clearUsage` (#396) and `clearTotalMarks` (#512), added after the
    /// record was first saved, may be missing: such a record still finishes its restore.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        restoredAt = try container.decode(Date.self, forKey: .restoredAt)
        timeZone = try container.decodeIfPresent(TimeZone.self, forKey: .timeZone)
        settings = try container.decodeIfPresent(TetherBackup.Settings.self, forKey: .settings)
        clearMarks = try container.decode([UUID].self, forKey: .clearMarks)
        clearUsage = try container.decodeIfPresent([UUID].self, forKey: .clearUsage) ?? []
        clearTotalMarks = try container.decodeIfPresent(Bool.self, forKey: .clearTotalMarks) ?? false
    }
}

/// Where the setup is kept, and the copy `KeptChoices` makes. It holds private keys, so the app keeps it in the Keychain.
protocol SecretStore: AnyObject {
    /// Nil when nothing is saved. Throws when something may be saved but can't be read now.
    func load() throws -> Data?
    func save(_ data: Data) throws
}

/// For demo launches and tests, which must not touch the Keychain.
final class InMemorySecrets: SecretStore {
    var data: Data?
    func load() -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
}

final class KeychainSecrets: SecretStore {
    private let query: [String: Any]

    /// `service` is another for `KeptChoices`, and in tests, which keep their own item apart from the app's.
    init(service: String = "tether.wireguard") {
        query = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "setup",
        ]
    }

    struct Failure: Error, CustomStringConvertible {
        let status: OSStatus
        var description: String { "Keychain error \(status)" }
    }

    func load() throws -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess: return out as? Data
        case errSecItemNotFound: return nil
        case let status: throw Failure(status: status) // locked since a restart, for example
        }
    }

    func save(_ data: Data) throws {
        // After first unlock, so the server can start in the background after a restart.
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attrs) { $1 } as CFDictionary, nil)
        }
        if status != errSecSuccess { throw Failure(status: status) }
    }
}

/// The saved setup. Nothing saved starts afresh with a new server key. Anything else that goes
/// wrong leaves the saved setup alone: nothing is saved and devices can't be added, so neither a
/// passing Keychain error nor a setup this version can't decode replaces the key every device was
/// set up with. `load()` tries again, `reset()` gives up on a setup that doesn't decode.
/// `setup.ready` is only ever a saved one: a device that scanned a code that wasn't saved could
/// never connect, since the next launch would make a different one.
final class WireGuardDevices {
    struct Unreadable: Error, CustomStringConvertible {
        var description: String { "the saved WireGuard setup can't be read" }
    }

    /// New keys, from a first launch or `reset()`, that couldn't be saved. They aren't used.
    struct Unsaved: Error, CustomStringConvertible {
        let reason: Error
        var description: String { "the new WireGuard keys can't be saved: \(reason)" }
    }

    private(set) var setup = WireGuardSetup.new()
    /// Why the saved setup couldn't be read, or new keys saved, until it works.
    private(set) var loadError: Error?
    /// Why the setup that loaded has no ready device: making one couldn't be saved. `prepareReady()` tries again.
    private(set) var readyError: Error?
    /// Got it on `guestNote` isn't saved yet, see `saveDismissal`.
    private var dismissalUnsaved = false
    private let secrets: SecretStore

    init(secrets: SecretStore) {
        self.secrets = secrets
        load()
    }

    /// Reads the saved setup, again after a failure. Does nothing once it has worked.
    func load() {
        do {
            guard let data = try secrets.load() else {
                try startAfresh()
                return
            }
            guard let saved = try? JSONDecoder().decode(WireGuardSetup.self, from: data) else { throw Unreadable() }
            setup = saved
            loadError = nil
            dropOldKeys(saved: data)
            prepareReady() // a setup saved before there were ready devices has none
        } catch {
            loadError = error
        }
    }

    /// Older versions saved every device's private key. Decoding left them out, and this saves
    /// that, so they leave the Keychain now rather than with the next change. A save that fails
    /// loses nothing: the old setup stays saved, the devices still connect, and the next save
    /// drops the keys. A dropped key is saved empty, so it isn't saved again on every launch.
    private func dropOldKeys(saved data: Data) {
        struct Old: Decodable {
            struct Device: Decodable { var privateKey: Data? }
            var peers: [Device]
        }
        guard let old = try? JSONDecoder().decode(Old.self, from: data),
              old.peers.contains(where: { !($0.privateKey ?? Data()).isEmpty }) else { return }
        try? save()
    }

    var loaded: Bool { loadError == nil }
    /// The saved setup is there but this version can't decode it, so only `reset()` gets past it.
    var needsReset: Bool { loadError is Unreadable }

    /// A new server key and no devices, replacing what's saved. Every device has to be added again.
    func reset() {
        do { try startAfresh() } catch { loadError = error }
    }

    /// A new server key and a ready device, used only once they're saved.
    private func startAfresh() throws {
        var fresh = WireGuardSetup.new()
        fresh.prepareReady()
        do { try secrets.save(JSONEncoder().encode(fresh)) } catch { throw Unsaved(reason: error) }
        setup = fresh
        loadError = nil
        readyError = nil
    }

    /// A backup's setup in place of this one (#372), with a new ready device, used only once it's
    /// saved, like `startAfresh`. Throws `Unsaved` and changes nothing when it can't be. `pending` is
    /// saved with it, in the same write (#388).
    func restore(_ restored: WireGuardSetup, pending: WireGuardSetup.PendingRestore? = nil) throws {
        var next = restored
        next.ready = nil
        next.prepareReady()
        next.pendingRestore = pending
        do { try secrets.save(JSONEncoder().encode(next)) } catch { throw Unsaved(reason: error) }
        setup = next
        loadError = nil
        readyError = nil
    }

    /// Makes the ready device when there is none, and keeps it only once it's saved. False when
    /// there's one already, all addresses are taken, or it couldn't be saved (see `readyError`).
    @discardableResult
    func prepareReady() -> Bool {
        guard loaded, setup.ready == nil else { return false }
        var next = setup
        next.prepareReady()
        guard next.ready != nil else { return false }
        do {
            try secrets.save(JSONEncoder().encode(next))
        } catch {
            readyError = error
            return false
        }
        setup = next
        readyError = nil
        return true
    }

    /// A new ready device in place of the one there is, so the old code never works again. The old one
    /// goes even when the new one can't be saved: then there's none until `prepareReady()` saves one
    /// (see `readyError`). The Keychain still has the old one then, so it comes back at the next launch,
    /// where `HotspotSession` replaces it before letting it in. False when nothing new was saved.
    @discardableResult
    func replaceReady() -> Bool {
        guard loaded else { return false }
        setup.ready = nil
        return prepareReady()
    }

    /// See `WireGuardSetup.claimReady`. False too when it couldn't be saved, and then nothing changes,
    /// so the next sample tries again.
    func claimReady(address: String, host: String, replacing: WireGuardSetup.Peer.ID? = nil, overWiFi: Bool = false) -> Bool {
        guard loaded else { return false }
        let before = setup
        guard setup.claimReady(address: address, host: host, replacing: replacing, overWiFi: overWiFi) else { return false }
        do {
            try save()
            return true
        } catch {
            setup = before
            return false
        }
    }

    /// See `WireGuardSetup.pointPeers`. Saves only when a device's host changes. False when none did,
    /// or it couldn't be saved, and then nothing changes.
    func point(_ addresses: Set<String>, at host: String, overWiFi: Bool = false) -> Bool {
        // Also a device at this address already: what a Wi-Fi network left to put back goes once it's
        // reached there on the hotspot.
        var next = setup
        next.pointPeers(addresses, at: host, overWiFi: overWiFi)
        guard next != setup else { return false }
        return change { $0.pointPeers(addresses, at: host, overWiFi: overWiFi) }
    }

    /// The pauses and schedules as `next` has them. False when it couldn't be saved, and then
    /// nothing changes.
    func update(_ next: WireGuardSetup) -> Bool {
        change { $0 = next }
    }

    /// See `WireGuardSetup.totalLimit`. False when it couldn't be saved, and then nothing changes.
    @discardableResult
    func limitTotal(_ limit: UInt64?) -> Bool {
        change { $0.totalLimit = limit }
    }

    /// False when the change couldn't be saved, and then nothing changes.
    @discardableResult
    func rename(_ id: WireGuardSetup.Peer.ID, to name: String) -> Bool {
        change { $0.renamePeer(id, to: name) }
    }

    /// See `WireGuardSetup.Peer.expires`. False when it couldn't be saved, and then nothing changes.
    @discardableResult
    func keep(_ id: WireGuardSetup.Peer.ID, until expires: Date?) -> Bool {
        change { $0.keepPeer(id, until: expires) }
    }

    /// See `WireGuardSetup.guestNote`. Only in memory, for the save of the guests' removal to take along:
    /// it stays when that can't be saved, for the next save.
    func noteGuests(_ note: WireGuardSetup.GuestNote) {
        guard loaded else { return }
        setup.guestNote = note
    }

    /// Got it. Gone from memory also when it can't be saved, so a later save doesn't bring it back.
    /// False then, and `saveDismissal` tries again.
    func dismissGuestNote() -> Bool {
        guard loaded else { return false }
        setup.guestNote = nil
        dismissalUnsaved = true
        do {
            try save()
            return true
        } catch {
            return false
        }
    }

    /// For a Got it that couldn't be saved: nothing else may need saving for a long time.
    func saveDismissal() {
        if dismissalUnsaved { try? save() }
    }

    private func change(_ apply: (inout WireGuardSetup) -> Void) -> Bool {
        guard loaded else { return false }
        let before = setup
        apply(&setup)
        do {
            try save()
            return true
        } catch {
            setup = before
            return false
        }
    }

    /// Forgets the finished restore, see `WireGuardSetup.pendingRestore`. False when there's none, or
    /// it couldn't be saved: then it stays, and `HotspotSession` tries again.
    @discardableResult
    func clearPendingRestore() -> Bool {
        guard setup.pendingRestore != nil else { return false }
        return change { $0.pendingRestore = nil }
    }

    /// See `WireGuardSetup.pausePeer`. False when it couldn't be saved, and then nothing changes, since
    /// it wouldn't hold after a relaunch.
    @discardableResult
    func pause(_ id: WireGuardSetup.Peer.ID, _ pause: WireGuardSetup.Pause?, at now: Date = Date(), calendar: Calendar = .current) -> Bool {
        change {
            $0.followSchedule(of: id, at: now, calendar: calendar)
            $0.pausePeer(id, pause)
        }
    }

    /// See `WireGuardSetup.limitPeer`. False when it couldn't be saved, and then nothing changes.
    @discardableResult
    func limit(_ id: WireGuardSetup.Peer.ID, _ limit: UInt64?) -> Bool {
        change { $0.limitPeer(id, limit) }
    }

    /// See `WireGuardSetup.turnProxy`. False when it couldn't be saved, and then nothing changes.
    @discardableResult
    func proxy(on: Bool, at now: Date = Date(), calendar: Calendar = .current, resume: Bool = true) -> Bool {
        change {
            // Already on, this is a resume, see `followSchedule`.
            if on, resume, let proxy = $0.proxy, proxy.on { $0.followSchedule(of: proxy.id, at: now, calendar: calendar) }
            $0.turnProxy(on: on, resume: resume)
        }
    }

    /// False when the change couldn't be saved. Then the device stays, here and on the server, since
    /// it would come back with the next launch anyway.
    @discardableResult
    func remove(_ id: WireGuardSetup.Peer.ID) -> Bool {
        change { $0.removePeer(id) }
    }

    private func save() throws {
        try secrets.save(JSONEncoder().encode(setup))
        dismissalUnsaved = false
    }
}

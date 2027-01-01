import CommonCrypto
import CryptoKit
import Foundation
import Security

/// What a backup file holds (#372), inside the encryption: the server's key and the devices it lets
/// in, the proxy, and the settings. Its own type, not `WireGuardSetup`, so the file stays readable
/// when the saved setup changes. A field added later is optional and older versions ignore it, so
/// `format` only goes up when an older Tether couldn't restore the file right.
/// Never the ready device: a photographed code from before mustn't work again. Never this iPhone's
/// counts, carrier address or last stop. Foundation only, so `swift test` covers it.
struct TetherBackup: Codable, Equatable {
    static let currentFormat = 1

    var format = TetherBackup.currentFormat
    var made: Date
    /// The Tether that made it, "1.15.0 (812)".
    var app: String
    var serverPrivateKey: Data
    var devices: [Device]
    var proxy: Proxy?
    /// Nil leaves the settings here as they are.
    var settings: Settings?
    /// The total limit (#512). Nil in a backup from before there was one, which leaves this
    /// iPhone's as it is.
    var totalLimit: TotalLimit?

    struct TotalLimit: Codable, Equatable {
        /// Per month, in bytes. Nil turns it off.
        var bytes: UInt64?
    }

    struct Device: Codable, Equatable {
        var id: UUID
        var name: String
        var publicKey: Data
        var address: String
        var host: String?
        var hotspotHost: String?
        var pause: WireGuardSetup.Pause?
        var limit: UInt64?
        var schedule: WireGuardSetup.Schedule?
        /// When a guest's device goes (#525), in seconds since 1970. Nil stays.
        var expires: Double?
    }

    struct Proxy: Codable, Equatable {
        var id: UUID
        var on: Bool
        var pause: WireGuardSetup.Pause?
        var limit: UInt64?
        var schedule: WireGuardSetup.Schedule?
    }

    /// The choices in Settings, each saved back under its own key. A missing one is left alone.
    struct Settings: Codable, Equatable {
        var idleStopAfter: Int?
        var lowBatteryStop: Int?
        var onlyThroughVPN: Bool?
        var resetDay: Int?
        var dns: String?
        var dnsOther: String?
        var dnsControlD: String?
        var localNetworks: Bool?
        /// Cellular data while sharing on Wi-Fi (#507).
        var wifiUseCellular: Bool?
        /// By `NoticeKind` raw value.
        var notify: [String: Bool]?
    }

    init(setup: WireGuardSetup, settings: Settings?, made: Date, app: String) {
        self.made = made
        self.app = app
        serverPrivateKey = setup.serverPrivateKey
        // Not a guest whose time is up and is still to be removed (#525).
        devices = setup.peers.filter { $0.expires.map { $0 > made } ?? true }.map {
            Device(id: $0.id, name: $0.name, publicKey: $0.publicKey, address: $0.address, host: $0.host,
                   hotspotHost: $0.hotspotHost, pause: $0.pauseWithoutSchedule(at: made), limit: $0.limit, schedule: $0.schedule,
                   expires: $0.expires?.timeIntervalSince1970)
        }
        proxy = setup.proxy.map { Proxy(id: $0.id, on: $0.on, pause: $0.pauseWithoutSchedule(at: made), limit: $0.limit, schedule: $0.schedule) }
        self.settings = settings
        totalLimit = TotalLimit(bytes: setup.totalLimit)
    }

    /// The setup it restores, without a ready device, once every value makes sense: the keys are
    /// keys, the addresses are the devices' own and taken once, and so are the ids, the proxy's
    /// included, since they key the counts. Names are cleaned up as a typed one is.
    func setup() throws -> WireGuardSetup {
        guard format >= 1,
              serverPrivateKey.count == 32,
              (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: serverPrivateKey)) != nil,
              devices.count <= 253,
              totalLimit?.bytes.map({ $0 >= DataLimit.minBytes && Double($0) <= DataLimit.maxGB * 1e9 }) ?? true
        else { throw Backup.Failure.unreadable }
        let serverPublicKey = WireGuardSetup.publicKey(of: serverPrivateKey)
        let addresses = Set((2...254).map { WireGuardSetup.subnet + String($0) })
        var ids = Set(proxy.map { [$0.id] } ?? [])
        var used = Set<String>()
        var keys = Set<Data>()
        func checked(_ schedule: WireGuardSetup.Schedule?) throws -> WireGuardSetup.Schedule? {
            guard let schedule, !schedule.days.isEmpty else { return nil }
            guard schedule.isValid else { throw Backup.Failure.unreadable }
            return schedule
        }
        let peers = try devices.map { device in
            guard device.publicKey.count == 32, device.publicKey != serverPublicKey,
                  addresses.contains(device.address),
                  (device.host?.count ?? 0) <= 255, (device.hotspotHost?.count ?? 0) <= 255,
                  ids.insert(device.id).inserted, used.insert(device.address).inserted, keys.insert(device.publicKey).inserted
            else { throw Backup.Failure.unreadable }
            let printable = String(String.UnicodeScalarView(device.name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            let name = DeviceName.saved(printable)
            return WireGuardSetup.Peer(id: device.id, name: name.isEmpty ? "Device" : name, publicKey: device.publicKey,
                                       address: device.address, host: device.host, hotspotHost: device.hotspotHost, paused: device.pause, limit: device.limit,
                                       schedule: try checked(device.schedule), expires: device.expires.map(Date.init(timeIntervalSince1970:)))
        }
        return WireGuardSetup(serverPrivateKey: serverPrivateKey, peers: peers,
                              proxy: try proxy.map { WireGuardSetup.Proxy(id: $0.id, on: $0.on, paused: $0.pause, limit: $0.limit, schedule: try checked($0.schedule)) },
                              totalLimit: totalLimit?.bytes)
    }

    /// The total limit a restore would change here (#512), for the restore sheet, nil for none. A new
    /// one that `used` already reaches lets nothing through at once, and the row says so.
    func totalLimitChange(from current: UInt64?, used: UInt64) -> Settings.Change? {
        guard let totalLimit, totalLimit.bytes != current else { return nil }
        var new = DataLimit.label(totalLimit.bytes)
        if totalLimit.bytes.map({ used >= $0 }) == true { new = String(localized: "\(new). Nothing gets through", bundle: Copy.bundle) }
        return Settings.Change(title: Copy.totalLimit, old: DataLimit.label(current), new: new, id: Copy.inEnglish { Copy.totalLimit })
    }

    /// A device here, or the proxy, that can't connect after a restore, and why (#388). The restore
    /// sheet's warning lists these, and Restore checks they're still what it showed, by these
    /// fields only: a device's pause or host changes by itself and isn't in the warning.
    struct CutOff: Hashable {
        enum Reason: Hashable {
            /// Its key isn't in the backup.
            case notInBackup
            /// Its config has this iPhone's server key, which isn't the backup's.
            case otherServerKey
            /// The backup has its key at another address, which isn't the one its config uses.
            case otherAddress
            /// The proxy is on here, and off or missing in the backup.
            case proxyOff
            /// A guest whose time is up: the backup has it, and it isn't restored.
            case guestTimeOver

            /// Under its name in the warning.
            var text: String {
                switch self {
                case .notInBackup: String(localized: "Not in the backup. Stops connecting after the restore.", bundle: Copy.bundle)
                case .otherServerKey: String(localized: "Set up with this iPhone's current keys, which the backup replaces. Give it a new config after the restore.", bundle: Copy.bundle)
                case .otherAddress: String(localized: "The backup gives it another address. Give it a new config after the restore.", bundle: Copy.bundle)
                case .proxyOff: String(localized: "The backup turns it off.", bundle: Copy.bundle)
                case .guestTimeOver: String(localized: "Its guest time is over.", bundle: Copy.bundle)
                }
            }
        }

        var name: String
        /// Nil for the proxy.
        var publicKey: Data?
        var reason: Reason
    }

    /// What a restore over `here` at `now` gives: the backup's setup without the guests whose time is
    /// up (#525), with this iPhone's time for a device it has, and what's cut off or left out. The
    /// preview, its warning and the restore all take it from here. `here` is without its own guests
    /// whose time is up, see `HotspotSession.restoring`.
    func restoring(over here: WireGuardSetup?, at now: Date) throws -> (setup: WireGuardSetup, cutOff: [CutOff]) {
        var restored = try setup() // every entry checked, before any is left out
        var left: [WireGuardSetup.Peer] = []
        restored.peers = restored.peers.compactMap { peer in
            // By its id too: a backup from before its new config has its old key.
            let over = here?.expiredGuests?.contains { $0.publicKey == peer.publicKey || $0.id == peer.id } == true
            let mine = here?.peers.first { $0.publicKey == peer.publicKey } ?? here?.peers.first { $0.id == peer.id }
            guard !over, mine != nil || peer.expires.map({ $0 > now }) ?? true else {
                left.append(peer)
                return nil
            }
            var peer = peer
            if let mine { peer.expires = mine.expires }
            return peer
        }
        restored.expiredGuests = here?.expiredGuests
        restored.remember(left.map { WireGuardSetup.ExpiredGuest(id: $0.id, publicKey: $0.publicKey) })
        return (restored, (here.map(cutOff(from:)) ?? []) + left.map { CutOff(name: $0.name, publicKey: $0.publicKey, reason: .guestTimeOver) })
    }

    /// What a restore over `here` cuts off: the devices in its order, then the proxy. A device's
    /// config can't be changed from here, so it needs its key in the backup, the same server key and
    /// the same address (the server lets a key in only from its own, see apply in WireGuard/peers.go).
    func cutOff(from here: WireGuardSetup) -> [CutOff] {
        let addresses = Dictionary(devices.map { ($0.publicKey, $0.address) }, uniquingKeysWith: { first, _ in first })
        let sameServer = serverPrivateKey == here.serverPrivateKey
        var cut = here.peers.compactMap { peer -> CutOff? in
            let reason: CutOff.Reason
            if let address = addresses[peer.publicKey] {
                if !sameServer { reason = .otherServerKey } else if address != peer.address { reason = .otherAddress } else { return nil }
            } else {
                reason = .notInBackup
            }
            return CutOff(name: peer.name, publicKey: peer.publicKey, reason: reason)
        }
        // See `HotspotSession.restoreWireGuard`: the proxy here takes the backup's on, or goes off.
        if here.proxy?.on == true, proxy?.on != true { cut.append(CutOff(name: ProxyStatus.name, publicKey: nil, reason: .proxyOff)) }
        return cut
    }
}

private extension Scheduled {
    /// Its pause as a backup made at `made` keeps it (#347): the schedule's own stays behind, as the
    /// restored schedule makes it again, leaving the person's timed pause that it made longer.
    func pauseWithoutSchedule(at made: Date) -> WireGuardSetup.Pause? {
        guard let applied, applied.owns, paused == .until(applied.end) else { return paused }
        return applied.manual.flatMap { $0 > made ? .until($0) : nil }
    }
}

/// On the main actor, like Settings, which writes the same keys.
@MainActor
extension TetherBackup.Settings {
    /// What Settings has now.
    init(from defaults: UserDefaults) {
        idleStopAfter = IdleStop.After.saved(in: defaults).rawValue
        lowBatteryStop = LowBatteryStop.Level.saved(in: defaults).rawValue
        onlyThroughVPN = defaults.bool(forKey: HotspotSession.onlyThroughVPNKey)
        resetDay = ResetDay.saved(in: defaults).day
        dns = DNSChoice.saved(in: defaults).rawValue
        dnsOther = defaults.string(forKey: DNSChoice.otherKey) ?? ""
        dnsControlD = defaults.string(forKey: DNSChoice.controlDKey) ?? ""
        localNetworks = LocalNetworks.allowed(in: defaults)
        wifiUseCellular = defaults.bool(forKey: HotspotSession.useCellularKey)
        notify = Dictionary(uniqueKeysWithValues: NoticeKind.allCases.map { ($0.rawValue, $0.isOn(in: defaults)) })
    }

    /// What `apply` saves: a value this version doesn't know becomes what reading it would give
    /// anyway, the default, and a notification kind it doesn't know is left out. A restore keeps this
    /// in the Keychain until it's applied (#388), see `WireGuardSetup.PendingRestore`. The typed DNS
    /// addresses go as they are, as Settings saves them: the 1 MB cap on the file bounds them.
    var saved: TetherBackup.Settings {
        var saved = self
        saved.idleStopAfter = idleStopAfter.map { (IdleStop.After(rawValue: $0) ?? .default).rawValue }
        saved.lowBatteryStop = lowBatteryStop.map { (LowBatteryStop.Level(rawValue: $0) ?? .default).rawValue }
        saved.resetDay = resetDay.map { (ResetDay($0) ?? .default).day }
        saved.dns = dns.map { (DNSChoice(rawValue: $0) ?? .default).rawValue }
        saved.notify = notify?.filter { NoticeKind(rawValue: $0.key) != nil }
        return saved
    }

    /// A setting a restore changes, in Settings' words, for the restore sheet (#388).
    struct Change: Equatable {
        var title: String
        var old: String
        var new: String
        /// A notification switch, listed under Notify me when.
        var notice: Bool
        /// The row's name in its accessibility identifier: its title in English, in any language.
        var id: String

        init(title: String, old: String, new: String, notice: Bool = false, id: String? = nil) {
            self.title = title
            self.old = old
            self.new = new
            self.notice = notice
            self.id = id ?? title
        }

        /// Under its title on the row.
        var shown: String { String(localized: "\(old) → \(new)", bundle: Copy.bundle) }
        /// What VoiceOver reads for the row, which would say "right arrow" for the arrow.
        var spoken: String { String(localized: "\(title), \(old), changes to \(new)", bundle: Copy.bundle) }
    }

    /// The settings here that `apply` changes, in Settings' order, then the notification switches.
    /// Compared as they'd be saved, so a value this version doesn't know shows as its fallback, and
    /// one the file leaves out isn't a change. DNS is one row: what's typed for Other or Control D
    /// counts only while that's the choice. Without a VPN (`vpn` false), Only share through a VPN
    /// turned on says the devices are kept out.
    func changes(from defaults: UserDefaults, vpn: Bool) -> [Change] {
        let here = TetherBackup.Settings(from: defaults)
        let next = saved
        var changes: [Change] = []
        // Sendable: Xcode 26 won't pass another closure's into `inEnglish`.
        func add<Value: Equatable>(_ title: @autoclosure @Sendable () -> String, _ old: Value, _ new: Value?, notice: Bool = false, _ text: (Value) -> String) {
            guard let new, new != old else { return }
            changes.append(Change(title: title(), old: text(old), new: text(new), notice: notice, id: Copy.inEnglish { title() }))
        }
        let onOff = { (on: Bool) in on ? String(localized: "On", bundle: Copy.bundle) : String(localized: "Off", bundle: Copy.bundle) }
        add(Copy.idleStopSetting, here.idleStopAfter ?? 0, next.idleStopAfter) { (IdleStop.After(rawValue: $0) ?? .default).label }
        add(Copy.lowBatterySetting, here.lowBatteryStop ?? 0, next.lowBatteryStop) { (LowBatteryStop.Level(rawValue: $0) ?? .default).label }
        add(Copy.resetDaySetting, here.resetDay ?? 0, next.resetDay) { (ResetDay($0) ?? .default).label }
        add(Copy.onlyThroughVPNSetting, here.onlyThroughVPN ?? false, next.onlyThroughVPN) { $0 ? (vpn ? String(localized: "On", bundle: Copy.bundle) : String(localized: "On. \(Copy.keptOut)", bundle: Copy.bundle)) : String(localized: "Off", bundle: Copy.bundle) }
        add(Copy.useCellularChange, here.wifiUseCellular ?? false, next.wifiUseCellular, onOff)
        let dnsHere = DNS(choice: here.dns, other: here.dnsOther, controlD: here.dnsControlD)
        let dnsNext = next.dns != nil || next.dnsOther != nil || next.dnsControlD != nil
            ? DNS(choice: next.dns ?? here.dns, other: next.dnsOther ?? here.dnsOther, controlD: next.dnsControlD ?? here.dnsControlD) : nil
        add(Copy.dnsSetting, dnsHere, dnsNext, \.text)
        add(Copy.localNetworksChange, here.localNetworks ?? false, next.localNetworks, onOff)
        for kind in NoticeKind.allCases {
            add(kind.label, here.notify?[kind.rawValue] ?? true, next.notify?[kind.rawValue], notice: true, onOff)
        }
        return changes
    }

    /// Where lookups go, as one setting: the choice, and what's typed for it if it takes one.
    private struct DNS: Equatable {
        let choice: DNSChoice
        let typed: String

        init(choice: String?, other: String?, controlD: String?) {
            self.choice = choice.flatMap(DNSChoice.init(rawValue:)) ?? .default
            typed = switch self.choice {
            case .other: other ?? ""
            case .controlD: controlD ?? ""
            default: ""
            }
        }

        var text: String { typed.isEmpty ? choice.label : Copy.listed(choice.label, typed) }
    }

    /// Saves each one the file has, as `saved` gives it.
    func apply(to defaults: UserDefaults) {
        let saved = saved
        if let idleStopAfter = saved.idleStopAfter { defaults.set(idleStopAfter, forKey: IdleStop.After.key) }
        if let lowBatteryStop = saved.lowBatteryStop { defaults.set(lowBatteryStop, forKey: LowBatteryStop.Level.key) }
        if let onlyThroughVPN { defaults.set(onlyThroughVPN, forKey: HotspotSession.onlyThroughVPNKey) }
        if let resetDay = saved.resetDay { defaults.set(resetDay, forKey: ResetDay.key) }
        if let dns = saved.dns { defaults.set(dns, forKey: DNSChoice.key) }
        if let dnsOther { defaults.set(dnsOther, forKey: DNSChoice.otherKey) }
        if let dnsControlD { defaults.set(dnsControlD, forKey: DNSChoice.controlDKey) }
        if let localNetworks { defaults.set(localNetworks, forKey: LocalNetworks.key) }
        if let wifiUseCellular { defaults.set(wifiUseCellular, forKey: HotspotSession.useCellularKey) }
        for kind in NoticeKind.allCases {
            if let on = saved.notify?[kind.rawValue] { defaults.set(on, forKey: kind.key) }
        }
    }
}

/// The backup file: a plain header, then the JSON of `TetherBackup` sealed with AES-256-GCM under a
/// key from the passphrase (PBKDF2-HMAC-SHA256). The header is authenticated with it, so a changed
/// round count, salt or version can't open either.
///
///     offset  size  field
///     0       8     "TETHERBK"
///     8       1     container version, 1
///     9       1     key derivation, 1 = PBKDF2-HMAC-SHA256
///     10      4     rounds, big-endian
///     14      16    salt
///     30      12    nonce, then the ciphertext, then the 16-byte tag
///
/// Neither the passphrase, the key nor what's inside ever goes to the log.
enum Backup {
    static let fileExtension = "tetherbackup"
    /// The file's type, as Info.plist declares it (project.yml), for the share sheet and for opening
    /// the file from Files or Mail (#383). Fixed, not under the bundle ID, which a build can change.
    static let typeIdentifier = "com.vsvirskyi.tether.backup"
    /// OWASP's figure for PBKDF2-HMAC-SHA256. The same on every iPhone, so an old slow one doesn't make weaker files.
    static let rounds: UInt32 = 600_000
    /// What a file may ask for: fewer is no protection, more could freeze Tether for minutes.
    static let acceptedRounds: ClosedRange<UInt32> = 100_000...10_000_000
    static let minimumPassphrase = 12
    /// The most Restore reads, and Back up makes. 253 devices with plain names make well under 100 KB.
    static let maxSize = 1_000_000

    private static let magic = Data("TETHERBK".utf8)
    private static let version: UInt8 = 1
    private static let pbkdf2ID: UInt8 = 1
    private static let headerSize = 30
    /// The header, the nonce and the tag, with nothing sealed.
    private static let smallest = headerSize + 12 + 16

    enum Failure: Error, Equatable {
        case notABackup, cannotOpen, newer, unreadable, tooBig, tooBigToRestore, couldNotRead, couldNotMake, couldNotSave

        /// One line, shown where it happened.
        var text: String {
            switch self {
            case .notABackup: String(localized: "This isn't a Tether backup.", bundle: Copy.bundle)
            // AES-GCM can't tell a wrong passphrase from a changed byte, so this doesn't pretend to.
            case .cannotOpen: String(localized: "Tether can't open this backup. Check the passphrase. If it's right, the file is damaged.", bundle: Copy.bundle)
            case .newer: String(localized: "This backup is from a newer Tether. Update Tether, then restore it.", bundle: Copy.bundle)
            // It opened, so the passphrase was right.
            case .unreadable: String(localized: "Tether can't read this backup. It may come from another app or a broken Tether.", bundle: Copy.bundle)
            case .tooBig: String(localized: "The backup is too big to be a Tether backup.", bundle: Copy.bundle)
            // A name is cut to 40 characters, but one character can carry any number of accents, and a
            // DNS address typed in Settings has no limit.
            case .tooBigToRestore: String(localized: "This backup would be too big to restore. Shorten long device names or DNS addresses, then try again.", bundle: Copy.bundle)
            // Files couldn't hand it over: not downloaded from iCloud yet, say.
            case .couldNotRead: String(localized: "Tether couldn't read the file. Try again.", bundle: Copy.bundle)
            case .couldNotMake: String(localized: "The backup couldn't be made. Try again.", bundle: Copy.bundle)
            case .couldNotSave: String(localized: "The backup couldn't be saved. Nothing changed.", bundle: Copy.bundle)
            }
        }
    }

    struct KDFFailure: Error {
        let status: Int32
    }

    /// The passphrase, salt and round count to a 32-byte key. Tests pass a quick one.
    typealias KDF = (_ passphrase: Data, _ salt: Data, _ rounds: UInt32) throws -> Data

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // MARK: Sealing and opening

    /// The file for `backup`. Slow on purpose, so off the main thread.
    static func seal(_ backup: TetherBackup, passphrase: String, rounds: UInt32 = Backup.rounds, kdf: KDF = pbkdf2,
                     random: (Int) throws -> Data = randomBytes) throws -> Data {
        let plaintext: Data
        do { plaintext = try encoder.encode(backup) } catch { throw Failure.couldNotMake }
        // Restore refuses a file over the cap, so one that big would be no backup at all. Sealing adds
        // exactly the header, the nonce and the tag, so this is known before the slow key derivation.
        guard smallest + plaintext.count <= maxSize else { throw Failure.tooBigToRestore }
        return try seal(plaintext: plaintext, passphrase: passphrase, rounds: rounds, kdf: kdf, random: random)
    }

    static func seal(plaintext: Data, passphrase: String, rounds: UInt32, kdf: KDF, random: (Int) throws -> Data) throws -> Data {
        guard acceptedRounds.contains(rounds) else { throw Failure.couldNotMake }
        do {
            let salt = try random(16)
            guard salt.count == 16 else { throw Failure.couldNotMake }
            var header = magic
            header.append(contentsOf: [version, pbkdf2ID])
            header.append(contentsOf: withUnsafeBytes(of: rounds.bigEndian) { Array($0) })
            header.append(salt)
            let key = try kdf(bytes(of: passphrase), salt, rounds)
            // No nonce passed: CryptoKit picks a random one.
            let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), authenticating: header)
            guard let sealed = box.combined else { throw Failure.couldNotMake }
            return header + sealed
        } catch {
            throw Failure.couldNotMake
        }
    }

    /// The backup in `file`, checked to restore. Slow on purpose, so off the main thread. Any
    /// passphrase is tried: the 12-character rule is only for making one.
    static func open(_ file: Data, passphrase: String, kdf: KDF = pbkdf2) throws -> TetherBackup {
        let plaintext = try plaintext(of: file, passphrase: passphrase, kdf: kdf)
        struct Format: Decodable { var format: Int }
        guard let format = try? decoder.decode(Format.self, from: plaintext) else { throw Failure.unreadable }
        guard format.format <= TetherBackup.currentFormat else { throw Failure.newer }
        guard let backup = try? decoder.decode(TetherBackup.self, from: plaintext) else { throw Failure.unreadable }
        _ = try backup.setup()
        return backup
    }

    /// True when `file` opens to `backup` as JSON gives it back. A timed pause ends at seconds since
    /// 1970, which can come back a hair off: that's still the same backup.
    static func readsBack(_ file: Data, as backup: TetherBackup, passphrase: String, kdf: KDF = pbkdf2) -> Bool {
        guard let opened = try? open(file, passphrase: passphrase, kdf: kdf),
              let json = try? encoder.encode(backup),
              let expected = try? decoder.decode(TetherBackup.self, from: json) else { return false }
        return opened == expected
    }

    /// What `file` holds, decrypted. The header is read first, in plaintext, so a file from a newer
    /// Tether or one asking for absurd rounds is refused before any key is derived.
    static func plaintext(of file: Data, passphrase: String, kdf: KDF) throws -> Data {
        let file = Data(file) // indices from 0
        guard file.count >= smallest, file.prefix(magic.count) == magic else { throw Failure.notABackup }
        let fileVersion = file[8]
        let kdfID = file[9]
        guard fileVersion <= version, kdfID <= pbkdf2ID else { throw Failure.newer }
        let rounds = file[10..<14].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard fileVersion > 0, kdfID > 0, acceptedRounds.contains(rounds) else { throw Failure.cannotOpen }
        let header = file.prefix(headerSize)
        guard let key = try? kdf(bytes(of: passphrase), file[14..<headerSize], rounds),
              let box = try? AES.GCM.SealedBox(combined: file.suffix(from: headerSize)),
              let plaintext = try? AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: header) else {
            throw Failure.cannotOpen
        }
        return plaintext
    }

    /// The same passphrase typed with é as one character or two gives the same key.
    private static func bytes(of passphrase: String) -> Data {
        Data(passphrase.precomposedStringWithCanonicalMapping.utf8)
    }

    /// PBKDF2-HMAC-SHA256 from CommonCrypto, 32 bytes. Its status is checked: ignored, a failure
    /// would leave an all-zero key.
    static func pbkdf2(_ passphrase: Data, salt: Data, rounds: UInt32) throws -> Data {
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { out in
            passphrase.withUnsafeBytes { password in
                salt.withUnsafeBytes { salt in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         password.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                                         salt.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                                         out.baseAddress?.assumingMemoryBound(to: UInt8.self), 32)
                }
            }
        }
        guard status == kCCSuccess else { throw KDFFailure(status: status) }
        return key
    }

    /// From the system's generator. A failure throws: there's no weaker fallback.
    static func randomBytes(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure.couldNotMake }
        return bytes
    }

    /// Where iOS puts a copy of a file another app opens Tether with, see `RestoreFile.opened`.
    static var inbox: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Inbox", isDirectory: true)
    }

    /// The file at `url`, read only to one byte past `maxSize`: a file that has it is too big to be one.
    static func read(_ url: URL) throws -> Data {
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: maxSize + 1) ?? Data()
        } catch {
            throw Failure.couldNotRead
        }
        guard data.count <= maxSize else { throw Failure.tooBig }
        return data
    }

    // MARK: The passphrase

    /// The sheet's rule line covers the first two. Only `different` gets its own line, `mismatch`.
    enum PassphraseProblem: Equatable {
        case tooShort, notAgain, different
    }

    static var mismatch: String { String(localized: "The two don't match.", bundle: Copy.bundle) }

    /// Why a backup can't be made with what's typed yet, nil when it can. Characters, not bytes.
    static func passphraseProblem(_ passphrase: String, again: String) -> PassphraseProblem? {
        let typed = passphrase.precomposedStringWithCanonicalMapping
        if typed.count < minimumPassphrase { return .tooShort }
        if again.isEmpty { return .notAgain }
        return typed == again.precomposedStringWithCanonicalMapping ? nil : .different
    }

    // MARK: The words

    /// "Tether backup 2026-12-02.tetherbackup", on the local date.
    static func fileName(made: Date, calendar: Calendar) -> String {
        let day = calendar.dateComponents([.year, .month, .day], from: made)
        return String(format: "Tether backup %04d-%02d-%02d.%@", day.year ?? 0, day.month ?? 0, day.day ?? 0, fileExtension)
    }

    /// What the file holds, under Backup ready.
    static func contents(devices: Int) -> String {
        devices == 0 ? String(localized: "Your settings, and no devices.", bundle: Copy.bundle) : String(localized: "\(devices) devices and your settings.", bundle: Copy.bundle)
    }

    /// The restore's confirmation, naming what stops working here: the devices, then the proxy, then
    /// Add a device's code while it works (`codeWorks`): a device that scanned it but hasn't connected
    /// can't be seen, so it can't be listed.
    static func confirmation(cutOff: [TetherBackup.CutOff], codeWorks: Bool = false) -> String {
        // A guest whose time is up wasn't connecting anyway.
        let names = cutOff.filter { $0.reason != .proxyOff && $0.reason != .guestTimeOver }.map(\.name)
        var lines = [String(localized: "Tether uses the backup's keys and settings.", bundle: Copy.bundle)]
        if let last = names.last, let first = names.first {
            var list = last
            if names.count > 1 {
                let others = names.dropLast().dropFirst().reduce(first, Copy.listed)
                list = String(localized: "\(others) and \(last)", bundle: Copy.bundle)
            }
            lines.append(names.count == 1 ? String(localized: "\(list) stops connecting.", bundle: Copy.bundle) : String(localized: "\(list) stop connecting.", bundle: Copy.bundle))
        }
        if cutOff.contains(where: { $0.reason == .proxyOff }) { lines.append(String(localized: "The proxy turns off.", bundle: Copy.bundle)) }
        if codeWorks {
            lines.append(String(localized: "Add a device's code stops working too. Tether can't see a device that scanned it but hasn't connected yet, so that device needs a new code.", bundle: Copy.bundle))
        }
        lines.append(names.isEmpty ? String(localized: "Connected devices drop and connect again by themselves.", bundle: Copy.bundle) : String(localized: "The rest drop and connect again by themselves.", bundle: Copy.bundle))
        lines.append(String(localized: "A device set up with an address this iPhone doesn't have needs a new config, and its row says so.", bundle: Copy.bundle))
        return lines.dropFirst().reduce(lines[0], Copy.sentences)
    }
}

/// A backup file picked in Files, or opened in another app (#383), read in full or refused, before
/// the Restore sheet opens. No name when the picker itself failed.
struct RestoreFile: Identifiable {
    let id = UUID()
    let name: String
    let contents: Result<Data, Backup.Failure>

    /// A file from the picker is lent to Tether only while it reads it. The read is coordinated, so a
    /// file provider (iCloud Drive) writes or downloads the file first: it can wait for the network,
    /// so call it off the main actor.
    nonisolated static func read(_ url: URL) -> RestoreFile {
        let lent = url.startAccessingSecurityScopedResource()
        defer { if lent { url.stopAccessingSecurityScopedResource() } }
        var coordination: NSError?
        var contents: Result<Data, Backup.Failure> = .failure(.couldNotRead)
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordination) { readable in
            contents = Result { try Backup.read(readable) }.mapError { $0 as? Backup.Failure ?? .couldNotRead }
        }
        return RestoreFile(name: url.lastPathComponent, contents: contents)
    }

    /// A file another app opened Tether with (#383), read as a picked one is. Nil for a link, which
    /// isn't a backup to restore. Files lends the file where it is (Info.plist opens in place, which
    /// Files needs to open Tether on a tap); Mail and AirDrop hand Tether a copy in `inbox`
    /// (Documents/Inbox), which would keep the locked key there and in the iPhone's backups: it's
    /// deleted once read. A file anywhere else isn't Tether's to delete.
    nonisolated static func opened(_ url: URL, inbox: URL) -> RestoreFile? {
        guard url.isFileURL else { return nil }
        // Resolved both, since /var and /tmp are links into /private and iOS may name either.
        let inInbox = url.resolvingSymlinksInPath().deletingLastPathComponent().pathComponents
            .starts(with: inbox.resolvingSymlinksInPath().pathComponents)
        let file = read(url)
        if inInbox { try? FileManager.default.removeItem(at: url) }
        return file
    }
}

/// Where a backup waits for the share sheet: its own folder in the temporary directory, readable only
/// while the iPhone is unlocked, and deleted when the Back up sheet closes and at each launch. Each
/// Back up is a job: closing the sheet or starting another ends it, and an ended job writes nothing,
/// so a slow one can't replace the file another sheet offers.
@MainActor
enum BackupExport {
    private static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("TetherBackup", isDirectory: true) }
    private(set) static var job: UUID?

    static func start() -> UUID {
        let id = UUID()
        job = id
        return id
    }

    /// The file's URL, or nil when `job` ended before it got here.
    static func write(_ file: Data, named name: String, job: UUID) throws -> URL? {
        guard job == self.job else { return nil }
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try file.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    static func remove() {
        job = nil
        try? FileManager.default.removeItem(at: folder)
    }
}

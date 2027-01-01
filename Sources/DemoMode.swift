#if DEBUG
import Foundation

// Fixed, fake app state for the UI tests (UITests/). On the simulator there is no Personal Hotspot
// and nothing to share, so a test launches the app with `-TetherDemo <scenario>` and gets one of
// these states instead.
//
// A demo runs the real HotspotSession once, against the fakes in Fakes.swift, so a screen shows only
// what the session itself publishes. Nothing runs after that: no WireGuard server, keep-alive audio,
// hotspot watcher, 1 s sampler, knock or scene observers. Model.swift has the few hooks, all inside
// `#if DEBUG`. Foundation only, and compiled out of Release builds.

enum DemoScenario: String, CaseIterable {
    /// Hotspot off.
    case waiting
    /// Like `waiting`, on the first launch: the screen before iOS asks for Local Network access.
    case localNetworkIntro
    /// Hotspot off, and the Keychain is locked: the problem shows from launch, and there's no QR code.
    case wireGuardLockedWaiting
    /// Hotspot on, no device yet: only Add a device.
    case noDevices
    /// Two devices, the iPad connected and the Windows PC not, and a speed.
    case sharing
    /// Like `sharing`, but the iPad is a guest until 7:00 PM (#525).
    case guest
    /// Like `guest`, with the iPad off and at an old address, and its time up `connectsAfter` seconds after launch.
    case guestEnds
    /// Like `sharing`, but the Keychain is locked: WireGuard isn't running and there's no QR code.
    case wireGuardLocked
    /// Like `sharing`, but the saved WireGuard keys can't be decoded, so only starting over gets past it.
    case wireGuardNeedsReset
    /// Hotspot on, a first launch whose new WireGuard keys can't be saved: no QR code, and WireGuard isn't running.
    case wireGuardUnsaved
    /// Like `sharing`, but nothing can be saved: there's no QR code for the next device, and renaming or
    /// removing a device doesn't save. The devices still connect.
    case qrCodeUnsaved
    /// Like `sharing`, with two days left before this build stops opening.
    case expiring
    /// Like `sharing`, with notifications turned off for Tether in Settings.
    case notificationsOff
    /// Like `sharing`, and it asks for permission on screen at launch, through the real notification
    /// center, if it never asked. Leaving the screen posts `notice`.
    case notifying
    /// Like `sharing`, opened on the Settings sheet with notifications allowed, for the
    /// screenshot.
    case settingsScreen
    /// Like `sharing`, but iOS blocks Tether's replies: Local Network is off for Tether.
    case localNetworkDenied
    /// Like `sharing`, and a device keeps trying to connect with a config that no longer works.
    case staleConfig
    /// Like `noDevices`, opened on the Add a device sheet, for the screenshot.
    case addDeviceScreen
    /// Like `addDeviceScreen`, with Computer picked.
    case addDeviceComputer
    /// Like `addDeviceComputer`, on a carrier that gives the iPhone IPv6 only: Tether listens on a
    /// documentation IPv6 address, so the page's address is IPv6 and the sheet says a computer needs it.
    case addDeviceComputerIPv6
    /// Like `addDeviceScreen`, on a carrier that gives the iPhone IPv6 only with the hotspot off and no
    /// name, so there's nowhere to point an iPhone's code or a computer's file: only Android's shows.
    case addDeviceNoAddress
    /// Like `sharing`, opened on the Add a device sheet as if the Windows PC had just downloaded
    /// the code: its tunnel isn't on yet.
    case addDeviceWaiting
    /// Like `addDeviceWaiting`, for the iPad, which is connected.
    case addDeviceDone
    /// Like `addDeviceDone`, but nothing can be saved, so the iPad's new name doesn't save.
    case addDeviceDoneUnsaved
    /// Like `sharing`, but the Windows PC's config points at an IPv6 address this iPhone had before,
    /// the way a new cellular session moves it on an IPv6-only carrier, so it needs adding again.
    case oldAddress
    /// Like `oldAddress` on a carrier that gives the iPhone IPv6 only, but the Windows PC's config uses
    /// this iPhone's name, which the demo's mDNS never answers (#65).
    case nameNotAnswered
    /// Like `sharing`, but the iPad is paused: its tunnel is up, and nothing gets through.
    case paused
    /// Like `sharing`, and a device at 172.20.10.3 on the hotspot isn't on WireGuard or the proxy
    /// (#109). The iPad answers the knock too, from where its handshake comes, so it isn't listed.
    case notUsingTether
    /// Like `sharing`, with a VPN that carries IPv4 only while IPv6 goes around it (#334).
    case vpnIPv4Only
    /// Like `sharing`, with the proxy on (#78): two connections open, 85 MB this month.
    case proxy
    /// Like `proxy`, on a carrier that gives the iPhone IPv6 only: the proxy listens at 172.20.10.1 and
    /// at the hotspot's IPv6 address, which Apple devices need there.
    case proxyIPv6
    /// Like `sharing`, opened on Add a device's proxy path, with the proxy on and no page through it yet.
    case addDeviceProxy
    /// Like `addDeviceProxy`, with a device's page going through the proxy, so it's working.
    case addDeviceProxyWorking
    /// Like `noDevices`: a moment after Add a device lets its code in, a device that scanned it
    /// connects from the hotspot, so a test walks the sheet from the code to connected (#315).
    case addDeviceConnects
    /// Like `sharing`, with Only share through a VPN on and no VPN: the devices are kept out (H1).
    case vpnBlocked
    /// Like `sharing`, after sharing stopped at 4:00 PM today with no device connected for 30
    /// minutes: Home's note says so until Got it (H3).
    case stoppedIdle
    /// Like `stoppedIdle`, stopped at 20% battery.
    case stoppedBattery
    /// Three devices against their limits (M2): the iPad near its 10 GB, connected, the Windows PC
    /// paused at its 5 GB, and a Pixel resumed over its 1 GB, connected.
    case limits
    /// Like `sharing`, near a 3.3 GB total limit (#512) with the iPad's 3.12 GB.
    case totalNear
    /// Like `sharing`, past a 3 GB total limit, so nothing gets through.
    case totalBlocked
    /// Like `sharing`, with every warning and a note on Home at once (M13): the battery at the stop
    /// level, a stale config, two days before this build stops opening, and the last stop.
    case manyWarnings
    /// Like `sharing`, opened on Add a device's proxy path with the proxy never turned on (H5).
    case addDeviceProxyOff
    /// Like `sharing`, with Home's note that offers notifications (M7).
    case askNotifications
    /// Like `oldAddress`, opened on Add a device to give the Windows PC a new config (M1).
    case replaceDevice
    /// Like `sharing`, but the iPad answered none of its 20 pings and has no connection open (#378).
    case linkNoReply
    /// Like `sharing`, opened on Settings' Restore sheet (#372) with a backup made at launch elsewhere:
    /// another server key, the iPad with its own key, a MacBook whose saved name restore cleans up, the
    /// proxy on, and the 15th as the reset day. Its passphrase is `DemoState.backupPassphrase`.
    case restoreBackup
    /// Like `restoreBackup`, with a guest in the backup whose time ran out since it was made (#525).
    case restoreBackupGuest
    /// Like `restoreBackup`, with a backup whose container is from a newer Tether.
    case restoreBackupNewer
    /// Like `restoreBackup`, with Add a device closed a moment ago and a device that connected with its
    /// code since the server last read the handshakes: Restore reads them, and finds the list changed (#388).
    case restoreBackupNewDevice
    /// Like `restoreBackup`, on the first launch, with the backup tapped in Files (#383): iOS's copy
    /// waits behind the screen about Local Network, and Continue goes on to Settings' Restore sheet.
    case restoreOpenedFile
    /// Like `sharing`, with Home's note on anonymous stats (#431), a crash and a day's exits waiting.
    case stats
    /// Like `sharing`, but the file with what each device used each day can't be read (#348).
    case historyUnreadable
    /// Hotspot off, on a Wi-Fi network: Tether offers to share there.
    case wifiWaiting
    /// Like `sharing`, over that Wi-Fi network at 192.168.1.23.
    case wifiSharing
    /// Like `wifiSharing`, and the iPhone's name is answered on that network.
    case wifiNamed
    /// Like `wifiSharing`, and the iPhone's internet goes out over that network, not cellular.
    case wifiInternet
    /// Like `wifiInternet`, with cellular data on (#507), so the devices go out over cellular.
    case wifiCellular
    /// Like `wifiSharing`, with cellular data on and a VPN, so the devices follow the iPhone's connection.
    case wifiCellularVPN
    /// Like `wifiInternet`, with cellular data on where Tether can't tell whether a VPN is on.
    case wifiCellularUnknownVPN
    /// Like `wifiInternet`, with cellular data on and none there, so the devices have no internet.
    case wifiNoCellular
    /// Like `wifiSharing`, and then the iPhone joined another network, which ended it.
    case wifiLeft
    /// Like `wifiSharing`, and then the network gave the iPhone another address, which ended it.
    case wifiAddressChanged
    /// Like `wifiSharing`, and then Tether couldn't watch the network, which ended it.
    case wifiInterrupted

    /// Like `sharing`, but no device is connected: Tether is ready.
    case disconnected
    /// Like `disconnected`, with the proxy on and two connections open: only the proxy is in use.
    case proxyOnly
    /// Like `wifiSharing`, but no device is connected.
    case wifiDisconnected
    /// Like `sharing`, with every note that can be dismissed at once and the expiry warning: the notes
    /// fold and the warning stays.
    case manyNotes
    /// Like `restoreBackup`, with many devices with long names here and Add a device's code still
    /// working: the longest confirmation.
    case restoreBackupLong

    /// The demos on a Wi-Fi network instead of the hotspot.
    var onWiFi: Bool { [.wifiWaiting, .wifiSharing, .wifiNamed, .wifiInternet, .wifiLeft, .wifiAddressChanged, .wifiInterrupted, .wifiDisconnected].contains(self) || useCellular }

    /// The demos with the cellular data switch on.
    var useCellular: Bool { [.wifiCellular, .wifiCellularVPN, .wifiCellularUnknownVPN, .wifiNoCellular].contains(self) }

    static let argument = "-TetherDemo"

    /// Local 2026-10-17 18:00. The expiry warning is relative to this.
    static let now = Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 17, hour: 18))!

    /// What `notifying` posts.
    static let notice = Notice(kind: .connected, id: "demo", title: "iPad connected", body: "It's using this iPhone's data now.")

    /// The scenario named after `-TetherDemo` in the launch arguments, nil in a normal launch.
    static var current: DemoScenario? {
        let args = ProcessInfo.processInfo.arguments
        guard let flag = args.firstIndex(of: argument) else { return nil }
        guard args.indices.contains(flag + 1), let scenario = DemoScenario(rawValue: args[flag + 1]) else {
            fatalError("\(argument) needs one of: \(allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return scenario
    }
}

/// The notification center of a demo launch: the permission its scenario says, and nothing is ever asked or posted.
@MainActor
final class DemoNoticeCenter: NoticeCenter {
    private let state: NoticePermission
    init(_ state: NoticePermission) { self.state = state }
    func permission() async -> NoticePermission { state }
    func ask() async -> Bool { false }
    func add(_ notice: Notice) async {}
    func schedule(_ notice: Notice, after: TimeInterval) async {}
    func remove(_ id: String) {}
}

/// A Keychain that is locked until the first unlock after a restart: it can't be read or written.
final class LockedSecrets: SecretStore {
    struct Locked: Error {}
    func load() throws -> Data? { throw Locked() }
    func save(_ data: Data) throws { throw Locked() }
}

/// A Keychain that reads but refuses every save, the way a build without its Keychain entitlement does.
final class UnsavableSecrets: SecretStore {
    private let data: Data?
    init(_ data: Data?) { self.data = data }
    func load() -> Data? { data }
    func save(_ data: Data) throws { throw KeychainSecrets.Failure(status: -34018) }
}

struct DemoState {
    let scenario: DemoScenario
    private(set) var running = true
    private(set) var downSpeed = 0.0
    private(set) var upSpeed = 0.0
    /// How many whole seconds `addDeviceConnects` waits with the code let in, long enough for a UI test to see the code first,
    /// also on GitHub's slower runners, where 8 was too short and the device had connected before the test looked.
    var connectsAfter = 20

    static func fromLaunchArguments() -> DemoState? {
        DemoScenario.current.map(DemoState.init)
    }

    init(_ scenario: DemoScenario) {
        self.scenario = scenario
        guard ![.waiting, .wireGuardLockedWaiting, .localNetworkIntro, .addDeviceNoAddress, .wifiWaiting].contains(scenario) else {
            running = false
            return
        }
        if [.noDevices, .wireGuardUnsaved, .addDeviceScreen, .addDeviceComputer, .addDeviceComputerIPv6, .addDeviceConnects].contains(scenario) { return }
        // -demoDownSpeed sets another, for a test of a wide peak (#406). At most 200 Mbit/s: the 30 s
        // of history it seeds come out of the iPad's 600 MB today, which a faster one would overrun.
        let chosen = UserDefaults.standard.double(forKey: "demoDownSpeed")
        // Nothing gets through at the total limit.
        guard scenario != .totalBlocked else { return }
        guard ![.disconnected, .wifiDisconnected].contains(scenario) else { return }
        downSpeed = chosen > 0 ? min(chosen, 200_000_000) : 3_200_000
        upSpeed = 400_000
    }

    /// Where the WireGuard setup is "kept". Never the Keychain.
    func secrets() -> SecretStore {
        let secrets = InMemorySecrets()
        switch scenario {
        case .sharing, .guest, .guestEnds, .totalNear, .totalBlocked, .wireGuardLocked, .expiring, .qrCodeUnsaved, .notificationsOff, .notifying, .settingsScreen, .addDeviceWaiting, .addDeviceDone, .addDeviceDoneUnsaved, .localNetworkDenied, .oldAddress, .nameNotAnswered, .staleConfig, .paused, .notUsingTether, .vpnIPv4Only,
             .proxy, .proxyIPv6, .addDeviceProxy, .addDeviceProxyWorking,
             .vpnBlocked, .stoppedIdle, .stoppedBattery, .limits, .manyWarnings, .addDeviceProxyOff, .askNotifications, .replaceDevice, .linkNoReply,
             .restoreBackup, .restoreBackupGuest, .restoreBackupNewer, .restoreBackupNewDevice, .restoreOpenedFile, .stats, .historyUnreadable,
             .wifiWaiting, .wifiSharing, .wifiNamed, .wifiInternet, .wifiLeft, .wifiAddressChanged, .wifiInterrupted,
             .wifiCellular, .wifiCellularVPN, .wifiCellularUnknownVPN, .wifiNoCellular,
             .disconnected, .proxyOnly, .wifiDisconnected, .manyNotes, .restoreBackupLong:
            var setup = WireGuardSetup.new()
            // `guestEnds`: off and at an old address, so its screen offers a new config for the sheet to close.
            let ipad = setup.addPeer(name: "iPad", host: scenario == .guestEnds ? "2001:db8::1" : nil)
            if scenario == .paused, let ipad { setup.pausePeer(ipad.id, .byYou) }
            if [.guest, .guestEnds].contains(scenario), let ipad { setup.keepPeer(ipad.id, until: DemoScenario.now.addingTimeInterval(3600)) }
            // A 10 GB limit, so its screen shows the meter. The Windows PC has none.
            if let ipad { setup.limitPeer(ipad.id, 10_000_000_000) }
            // A documentation address. The demo listens on 172.20.10.1, so it's an old one.
            let name = scenario == .nameNotAnswered ? HostName.name(for: setup.serverPublicKey) : nil
            let pc = setup.addPeer(name: "Windows PC", host: [.oldAddress, .replaceDevice].contains(scenario) ? "2001:db8::1" : name)
            if scenario == .limits {
                if let pc { setup.limitPeer(pc.id, 5_000_000_000) }
                if let pixel = setup.addPeer(name: "Pixel") { setup.limitPeer(pixel.id, 1_000_000_000) }
            }
            if scenario == .restoreBackupLong {
                for name in ["Living room Apple TV 4K, third generation", "Grandma's Android tablet in the kitchen", "Travel router in the camper van",
                             "PlayStation 5 in the upstairs bedroom", "Work laptop with the broken Wi-Fi card"] {
                    _ = setup.addPeer(name: name)
                }
            }
            if Self.proxyOn.contains(scenario) || scenario == .proxyOnly { setup.turnProxy(on: true) }
            setup.totalLimit = scenario == .totalNear ? 3_300_000_000 : scenario == .totalBlocked ? 3_000_000_000 : nil
            secrets.data = try? JSONEncoder().encode(setup) // no ready device yet: loading makes and saves one
        case .wireGuardNeedsReset:
            secrets.data = Data("not a WireGuard setup".utf8) // undecodable, like a setup from a newer version
        default: break
        }
        switch scenario {
        case .wireGuardLocked, .wireGuardLockedWaiting: return LockedSecrets()
        case .wireGuardUnsaved, .qrCodeUnsaved, .addDeviceDoneUnsaved: return UnsavableSecrets(secrets.data)
        default: return secrets
        }
    }

    /// The settings, the notification switches all on and no idle stop at each launch, so one test's
    /// setting doesn't leak into the next. Never the app's own.
    /// Where a demo launch keeps its settings, see `settingsDefaults`.
    static let settingsSuite = "TetherDemo"

    /// Where `KeptChoices` keeps its copy. Never the Keychain, so a demo leaves the app's own alone.
    func choiceSecrets() -> SecretStore { InMemorySecrets() }

    func settingsDefaults() -> UserDefaults {
        UserDefaults.standard.removePersistentDomain(forName: Self.settingsSuite)
        return UserDefaults(suiteName: Self.settingsSuite)!
    }

    /// The log Settings shares, in its own folder, emptied at each launch. Never the app's.
    func debugLog() -> DebugLog {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TetherDemoLog")
        try? FileManager.default.removeItem(at: directory)
        return DebugLog(directory: directory, source: { [] })
    }

    /// Nil for `notifying`, which uses the real one.
    @MainActor
    func noticeCenter() -> NoticeCenter? {
        switch scenario {
        case .notifying: nil
        case .notificationsOff: DemoNoticeCenter(.denied)
        case .settingsScreen: DemoNoticeCenter(.allowed)
        default: DemoNoticeCenter(.notAsked)
        }
    }

    /// The iPad's tunnel is up, the Windows PC's isn't, so the list shows both states. In `paused` the
    /// session shows the iPad paused instead. In `limits` the Pixel's is up too.
    var connected: Set<String> {
        if scenario == .limits { return ["10.7.0.2", "10.7.0.4"] }
        return ([.sharing, .guest, .totalNear, .totalBlocked, .expiring, .qrCodeUnsaved, .notificationsOff, .notifying, .settingsScreen, .addDeviceWaiting, .addDeviceDone, .addDeviceDoneUnsaved, .oldAddress, .nameNotAnswered, .staleConfig, .paused, .notUsingTether, .vpnIPv4Only,
                 .vpnBlocked, .stoppedIdle, .stoppedBattery, .manyWarnings, .addDeviceProxyOff, .askNotifications, .replaceDevice, .linkNoReply,
                 .restoreBackup, .restoreBackupGuest, .restoreBackupNewer, .restoreBackupNewDevice, .restoreOpenedFile, .stats, .historyUnreadable,
                 .wifiSharing, .wifiNamed, .wifiInternet, .wifiLeft, .wifiAddressChanged, .wifiInterrupted,
                 .wifiCellular, .wifiCellularVPN, .wifiCellularUnknownVPN, .wifiNoCellular, .manyNotes, .restoreBackupLong] + Self.proxyOn).contains(scenario) ? ["10.7.0.2"] : []
    }

    /// The demos with the proxy on.
    private static let proxyOn: [DemoScenario] = [.proxy, .proxyIPv6, .addDeviceProxy, .addDeviceProxyWorking]

    /// A carrier that gives the iPhone IPv6 only: Tether listens on a documentation IPv6 address too.
    private var ipv6Only: Bool { [.addDeviceComputerIPv6, .addDeviceNoAddress, .proxyIPv6, .nameNotAnswered].contains(scenario) }

    /// When this build stops opening: two days on for `expiring` and `manyWarnings`, installed five
    /// days ago, never for the others.
    var expiry: AppExpiry.Profile? {
        [.expiring, .manyWarnings, .manyNotes].contains(scenario)
            ? AppExpiry.Profile(expires: DemoScenario.now.addingTimeInterval(2 * 86_400), created: DemoScenario.now.addingTimeInterval(-5 * 86_400))
            : nil
    }

    /// Home offers notifications at launch (M7).
    var offersNotifications: Bool { scenario == .askNotifications || scenario == .manyNotes }

    /// Home shows the note on anonymous stats (#431). A demo has nowhere to send, so only this one does.
    var showsStatsNote: Bool { scenario == .stats || scenario == .manyNotes }

    /// The stats queue, in its own folder, emptied at each launch. `stats` starts with a row of each
    /// kind from the demo's day. Never the app's.
    func statsQueue() -> StatsQueue {
        let queue = StatsQueue(url: FileManager.default.temporaryDirectory.appendingPathComponent("TetherDemoStats/stats-queue.json"))
        try? queue.delete()
        guard scenario == .stats else { return queue }
        let crash = StatsDiagnostic(StatsDiagnostic.Input(kind: .crash, end: DemoScenario.now, appVersion: "1.15",
                                                          osVersion: "iPhone OS 26.1 (23B85)", deviceType: "iPhone17,1",
                                                          exceptionType: 1, exceptionCode: 0, signal: 11))
        let exits = StatsDailyExits(end: DemoScenario.now, appVersion: "1.15", osVersion: "iPhone OS 26.1 (23B85)", deviceType: "iPhone17,1",
                                    background: .init(normal: 4, memoryPressure: 1), foreground: .init(normal: 2))
        let session = StatsSession(day: Stats.day(DemoScenario.now), appVersion: "1.15", iosMajor: 26, iphoneFamily: "iPhone17",
                                   length: .thirtyMinutesTo2Hours, endReason: .hotspotOff, devicesPeak: .two, drops: 1, dropsInCall: 0,
                                   dropsInBackground: 1, audioInterruptions: 0, keepaliveFailed: false, serverRestarts: 0,
                                   handshakesRejected: false, tcpFailedShare: .under1, udpSendFailed: false, proxyUsed: false,
                                   ipv6Only: false, vpnRule: false, dns: .cloudflare, data: .from1To10GB)
        let day = StatsDay(day: Stats.day(DemoScenario.now), appVersion: "1.15", iosMajor: 26, iphoneFamily: "iPhone17",
                           devicesSetUp: .two, daysUntilExpiry: .over7)
        // The newest of a day shows first, so the last two here are the Stats screen's first rows.
        _ = try? queue.append([.session(session), .day(day)]
            + [crash.map(StatsRow.diagnostic), exits.map(StatsRow.dailyExits)].compactMap { $0 }, now: DemoScenario.now)
        return queue
    }

    /// The stop Home's note tells of (H3): 4:00 PM on the demo's day.
    var lastStop: LastStop? {
        let at = DemoScenario.now.addingTimeInterval(-2 * 3600)
        return switch scenario {
        case .stoppedIdle, .manyWarnings, .manyNotes: LastStop(at: at, reason: .idle(.thirtyMinutes))
        case .stoppedBattery: LastStop(at: at, reason: .lowBattery(percent: 19))
        default: nil
        }
    }

    /// The settings a scenario starts with, in the demo's own suite: Only share through a VPN, and
    /// the last stop. Set or cleared for every scenario, so one doesn't leak into the next in a test run.
    private func seedSettings(_ settings: UserDefaults) {
        settings.set(scenario == .vpnBlocked, forKey: HotspotSession.onlyThroughVPNKey)
        settings.set(scenario.useCellular, forKey: HotspotSession.useCellularKey)
        if let lastStop { lastStop.save(to: settings) } else { LastStop.clear(in: settings) }
    }

    var localNetworkDenied: Bool { scenario == .localNetworkDenied }

    static let backupPassphrase = "demo backup passphrase"

    /// The backup the restore demos open, sealed at launch, nil for the others.
    func backupFile() -> Data? {
        guard [.restoreBackup, .restoreBackupGuest, .restoreBackupNewer, .restoreBackupNewDevice, .restoreOpenedFile, .restoreBackupLong].contains(scenario) else { return nil }
        var other = WireGuardSetup.new()
        _ = other.addPeer(name: "iPad")
        _ = other.addPeer(name: "MacBook\u{7}") // saved by another app or a bug: restore drops the bell
        var made = DemoScenario.now
        if scenario == .restoreBackupGuest, let guest = other.addPeer(name: "Anna's laptop") {
            other.keepPeer(guest.id, until: DemoScenario.now.addingTimeInterval(-60 * 60))
            made.addTimeInterval(-2 * 60 * 60) // a backup leaves out one whose time is already up
        }
        other.turnProxy(on: true)
        // The 15th changes the reset day. Only share through a VPN off is what the demo has, so it's no change.
        let backup = TetherBackup(setup: other, settings: TetherBackup.Settings(onlyThroughVPN: false, resetDay: 15),
                                  made: made, app: "1.15.0 (812)")
        guard var file = try? Backup.seal(backup, passphrase: Self.backupPassphrase) else { return nil }
        if scenario == .restoreBackupNewer { file[8] = 2 } // the container version
        return file
    }

    /// Where the restore demos' backup waits to be opened, as iOS puts a file tapped in Files in
    /// Documents/Inbox (#383), which only iOS may write to.
    static var inbox: URL { FileManager.default.temporaryDirectory.appendingPathComponent("DemoInbox", isDirectory: true) }

    /// The restore demos' backup, written to `inbox` for Model to open as one tapped in Files, nil for
    /// the others.
    func openedBackup() -> URL? {
        guard let file = backupFile() else { return nil }
        let url = Self.inbox.appendingPathComponent(Backup.fileName(made: DemoScenario.now, calendar: .current))
        do {
            try FileManager.default.createDirectory(at: Self.inbox, withIntermediateDirectories: true)
            try file.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    var showsLocalNetworkIntro: Bool { [.localNetworkIntro, .restoreOpenedFile].contains(scenario) }

    /// What the connected iPad used before today, in MB, from the 1st of the month: up and down (#348).
    private static let iPadsDays: [(up: UInt64, down: UInt64)] = [
        (3, 90), (6, 180), (40, 310), (0, 0), (0, 0), (4, 120), (8, 240), (5, 150),
        (14, 420), (8, 260), (0, 0), (2, 80), (3, 190), (2, 110), (3, 140), (2, 110),
    ]

    /// The days before today, counted as the app counts them, by day in `history` and for the month in
    /// `settings`, where the session reads it. Returns what the iPad used on them. The month is written
    /// for every scenario, so one's doesn't leak into the next in a test run.
    @MainActor
    private func seedDays(_ setup: WireGuardSetup?, in history: UsageHistoryStore, _ settings: UserDefaults) -> TrafficTotals {
        var month = MonthlyUsage(resetDay: ResetDay.saved(in: settings))
        defer { month.save(to: settings) }
        var used = TrafficTotals()
        // In `limits` it's all from today.
        if scenario == .sharing {
            history.add(TrafficTotals(bytesUp: 25_000_000, bytesDown: 350_000_000), to: UUID(), name: "Old laptop",
                        at: Calendar.current.date(byAdding: .day, value: -Self.iPadsDays.count, to: DemoScenario.now)!, in: .current)
        }
        guard scenario != .limits, let ipad = setup?.peers.first(where: { connected.contains($0.address) }) else { return used }
        for (index, day) in Self.iPadsDays.enumerated() {
            used += TrafficTotals(bytesUp: day.up * 1_000_000, bytesDown: day.down * 1_000_000)
            let at = Calendar.current.date(byAdding: .day, value: index - Self.iPadsDays.count, to: DemoScenario.now)!
            for (id, added) in month.record([ipad.id: used], at: at, calendar: .current) {
                history.add(added, to: id, name: ipad.name, at: at, in: .current)
            }
        }
        return used
    }

    /// The history a demo starts with, in memory. In `historyUnreadable` its file is a folder, which
    /// can't be read or written over.
    @MainActor
    private func usageHistory() -> UsageHistoryStore {
        UsageHistoryStore(url: scenario == .historyUnreadable ? FileManager.default.temporaryDirectory : nil)
    }

    /// The real session, run the way the app would have by the time the screen shows: the hotspot comes
    /// up or doesn't, the iPad's tunnel is up or not, and two samples a second apart give the speed.
    @MainActor
    func makeSession(log: @escaping @MainActor (String) -> Void = { _ in }) -> HotspotSession {
        let server = FakeServer()
        let page = FakePage()
        let clock = DemoClock()
        // As long as a carrier's address gets, in the documentation range, so the screen is tried at full length.
        let ipv6 = "2001:db8:9e74:4eaa:459:5cd0:7ec7:f792"
        let address = running && !scenario.onWiFi ? (ipv6Only ? ipv6 : Hotspot.host) : nil
        let wifi = DemoWiFi()
        // Stopped, so a slow test never looks unwatched, see `HotspotSession.wifiGap`.
        let instant = ContinuousClock.now
        let settings = UserDefaults(suiteName: Self.settingsSuite)!
        seedSettings(settings)
        // `manyWarnings`: 15%, not charging, under the 20% stop level.
        let lowBattery = scenario == .manyWarnings
        let secrets = secrets(), history = usageHistory()
        let setup = (try? secrets.load()).flatMap { try? JSONDecoder().decode(WireGuardSetup.self, from: $0) }
        let before = seedDays(setup, in: history, settings)
        let session = HotspotSession(devices: WireGuardDevices(secrets: secrets), server: server, keepAlive: FakeSound(),
                                     page: page, sceneActive: true, hotspotAddress: { address },
                                     carrierIPv6Only: { [scenario] in scenario == .addDeviceNoAddress },
                                     lowBatteryStop: { lowBattery ? .twenty : .never },
                                     battery: { _ in lowBattery ? LowBatteryStop.Battery(percent: 15, charging: false) : .unknown },
                                     dns: { DNSChoice.upstream(in: UserDefaults(suiteName: Self.settingsSuite)!) },
                                     blockLocal: { !LocalNetworks.allowed(in: UserDefaults(suiteName: Self.settingsSuite)!) },
                                     usageDefaults: settings, usageHistory: history,
                                     noteDefaults: settings, settingsDefaults: settings, now: { clock.now }, resetDay: { ResetDay.saved(in: UserDefaults(suiteName: Self.settingsSuite)!) },
                                     hostName: scenario == .wifiNamed ? FakeHostName() : nil,
                                     radio: { "CTRadioAccessTechnologyNR" },
                                     // A demo never has a VPN, so the switch in Settings keeps its devices out.
                                     internetVPN: { [scenario] in Interfaces.Reading(vpn: scenario == .wifiCellularVPN ? "utun4" : nil,
                                                                                     onlyFamily: scenario == .vpnIPv4Only ? .ipv4 : nil) },
                                     internetLeaves: { [scenario] _ in [.wifiInternet, .wifiCellular, .wifiCellularUnknownVPN, .wifiNoCellular].contains(scenario) },
                                     onlyThroughVPN: { UserDefaults(suiteName: Self.settingsSuite)!.bool(forKey: HotspotSession.onlyThroughVPNKey) },
                                     useCellular: { UserDefaults(suiteName: Self.settingsSuite)!.bool(forKey: HotspotSession.useCellularKey) },
                                     pinReading: { [scenario] in scenario == .wifiCellularVPN ? .detected : scenario == .wifiCellularUnknownVPN ? .unknown : .clear },
                                     wifiNetworks: { wifi.networks }, clock: { instant }, log: log)
        session.syncWithHotspot()
        if scenario.onWiFi {
            // Cellular data too, on any of them, so a switch turned on in one says it uses it.
            session.cellularPathChanged(scenario == .wifiNoCellular ? nil : 3)
            wifi.join(session)
            if scenario != .wifiWaiting, let offer = session.wifiOffer { session.approveWiFi(offer) }
        }
        page.becomeReady() // listening, as the real page does by the time the sheet shows its PAC address
        server.connected = connected
        // What the iPad used today: with the days before, 3.12 GB this month, for its screen. The Windows
        // PC used nothing.
        if connected.contains("10.7.0.2") {
            server.peerTraffic = ["10.7.0.2": TrafficTotals(bytesUp: 120_000_000 - before.bytesUp, bytesDown: 3_000_000_000 - before.bytesDown)]
        }
        // Where the iPad's handshake comes from, an address on the hotspot, for its screen (#73).
        if connected.contains("10.7.0.2") { server.endpoints = ["10.7.0.2": scenario.onWiFi ? "192.168.1.40:52345" : "172.20.10.2:52345"] }
        // The Windows PC last connected two hours ago, so its screen says when.
        server.handshakes = ["10.7.0.3": clock.now.addingTimeInterval(-2 * 3600)]
        if connected.contains("10.7.0.2") { server.handshakes["10.7.0.2"] = clock.now.addingTimeInterval(-30) }
        // The iPad's link to this iPhone, measured a minute ago, for its screen (#378).
        if connected.contains("10.7.0.2") {
            server.probes = ["10.7.0.2": scenario == .linkNoReply ? LinkQuality(sent: 20, got: 0, at: clock.now.addingTimeInterval(-60))
                                                                  : LinkQuality(sent: 20, got: 20, ping: 4, jitter: 1, at: clock.now.addingTimeInterval(-60))]
        }
        // The carrier, measured a minute ago (#378): 38 ms to 1.1.1.1, or no IPv4 route on an IPv6-only carrier.
        server.carrierAnswer = ipv6Only ? CarrierQuality(target: "1.1.1.1", noRoute: true, at: clock.now.addingTimeInterval(-60))
                                        : CarrierQuality(target: "1.1.1.1", sent: 20, got: 20, ping: 38, jitter: 6, at: clock.now.addingTimeInterval(-60))
        if [.staleConfig, .manyWarnings].contains(scenario) { server.stale = StaleConfig(kind: .device, at: clock.now) }
        // `limits`: the iPad at 95% of its 10 GB, the Windows PC at its 5 GB, the Pixel over its 1 GB.
        if scenario == .limits {
            server.peerTraffic = ["10.7.0.2": TrafficTotals(bytesUp: 500_000_000, bytesDown: 9_000_000_000),
                                  "10.7.0.3": TrafficTotals(bytesUp: 1_000_000_000, bytesDown: 4_000_000_000),
                                  "10.7.0.4": TrafficTotals(bytesUp: 100_000_000, bytesDown: 1_400_000_000)]
        }
        // The Diagnostics screen's counters: the iPad's traffic, and one connection the iPhone couldn't make.
        if connected.contains("10.7.0.2") {
            server.diagnostics = ServerDiagnostics(udpIn: 1_250, udpFrom: "172.20.10.2:52345",
                                                   packetsIn: 1_180, tcpTried: 42, tcpFailed: 1,
                                                   lastError: "TCP to 203.0.113.9:443: connect: connection refused")
        }
        // The proxy's devices: two pages open and 85 MB this month on its screen, or one page loading.
        if [.proxy, .proxyIPv6, .proxyOnly].contains(scenario) {
            server.proxyOpen = 2
            server.proxyTraffic = TrafficTotals(bytesUp: 5_000_000, bytesDown: 80_000_000)
        }
        if scenario == .addDeviceProxyWorking { server.proxyOpen = 1 }
        if scenario == .proxyIPv6 { server.proxyAddresses = ["\(Hotspot.host):8118", "[\(ipv6)]:8118"] }
        // A full graph in screenshots, ending at the same clock and current speeds as before.
        let seconds = (1...30).map { second in
            let downFactor = second == 30 ? 1 : 0.25 + 0.75 * pow(sin(Double(second) * .pi / 10), 2)
            let upFactor = second == 30 ? 1 : 0.2 + 0.8 * pow(cos(Double(second) * .pi / 8), 2)
            return TrafficTotals(bytesUp: UInt64(upSpeed * upFactor / 8), bytesDown: UInt64(downSpeed * downFactor / 8))
        }
        // The connected iPad carries all of it, so its screen has a full graph too (#382), as if it had
        // been open. Its count starts lower by as much, so its month ends where the screens expect.
        let ipad = session.wireGuardPeers.first { $0.address == "10.7.0.2" && connected.contains($0.address) }
        if let ipad, var used = server.peerTraffic[ipad.address] {
            for second in seconds {
                used.bytesUp -= second.bytesUp
                used.bytesDown -= second.bytesDown
            }
            server.peerTraffic[ipad.address] = used
            // The server's totals hold the iPad's, so the total in Settings agrees with its screen.
            server.totals = used
            session.deviceSpeed.readAsIfOpen(ipad.id)
        }
        clock.now = clock.now.addingTimeInterval(-29)
        session.sampleTraffic()
        for second in seconds {
            clock.now = clock.now.addingTimeInterval(1)
            server.totals += second
            if let ipad { server.peerTraffic[ipad.address]? += second }
            session.sampleTraffic()
        }
        // The first read paused the Windows PC and the Pixel at their limits. The Pixel is resumed over it.
        if scenario == .limits, let pixel = session.wireGuardPeers.first(where: { $0.name == "Pixel" }) {
            session.resumeWireGuardDevice(pixel.id)
        }
        switch scenario {
        case .wifiLeft:
            wifi.join(session, address: "10.0.0.7", gateway: "10.0.0.1")
        case .wifiAddressChanged:
            wifi.join(session, address: "192.168.1.57")
            session.syncWithHotspot()
        case .wifiInterrupted:
            server.renewError = FakeServer.Failure()
            session.syncWithHotspot()
        default: break
        }
        // The sampler's next read after it ended, which empties the speeds and who is connected.
        if scenario.onWiFi, !session.running { session.sampleTraffic() }
        // A watcher round reads the battery, which only it does.
        if scenario == .manyWarnings { session.watch() }
        // Stop with Tether on screen does nothing, which Home's note says (M11).
        if scenario == .manyNotes { session.stopNow() }
        if scenario == .restoreBackupLong {
            session.openAddWindow()
            session.closeAddWindow()
        }
        if scenario == .addDeviceProxyWorking { loadAPage(through: server, session) }
        if scenario == .addDeviceConnects { connectTheNextDevice(through: server, session) }
        if scenario == .guestEnds { endTheGuest(session, clock) }
        if scenario == .restoreBackupNewDevice {
            session.openAddWindow()
            session.closeAddWindow() // its code works 10 more minutes, and the demo's clock stands still
            if let ready = session.wireGuardReady { server.connectedUnread = [ready.address] }
        }
        if scenario == .notUsingTether {
            session.neighborsAnswered([HotspotKnock(address: "172.20.10.2", answer: .open),
                                       HotspotKnock(address: "172.20.10.3", answer: .refused)])
        }
        return session
    }

    /// The `addDeviceProxyWorking` demo's page: each second a device the proxy hadn't served gets
    /// bytes back, as the sampler would read them, so one is new to Add a device whenever it opened.
    /// A demo has no sampler, so this reads them. It stops once the session is gone, as in a unit test.
    @MainActor
    private func loadAPage(through server: FakeServer, _ session: HotspotSession) {
        Task { [weak session] in
            for i in 0..<60 {
                try? await Task.sleep(for: .seconds(1))
                guard let session else { return }
                server.proxyServed.insert("172.20.10.\(10 + i)")
                server.proxyTraffic += TrafficTotals(bytesUp: 1_000, bytesDown: 30_000)
                session.sampleTraffic()
            }
        }
    }
}

/// The Wi-Fi network a demo says the iPhone is on.
@MainActor
private final class DemoWiFi {
    private(set) var networks: [WiFiNetwork] = []

    func join(_ session: HotspotSession, address: String = "192.168.1.23", gateway: String = "192.168.1.1") {
        networks = [WiFiNetwork(name: "en0", index: 14, address: address, prefixLength: 24)]
        session.wifiPathChanged(WiFiPath(name: "en0", index: 14, gateways: [gateway]))
    }
}

/// The `addDeviceConnects` demo's device: once Add a device has let its code in for `connectsAfter` whole
/// seconds, a device that scanned the code connects from an address on the hotspot, as its first
/// handshake would show, and the sampler a demo doesn't have reads it. The wait counts while the
/// code is let in, which goes on for 10 minutes after the sheet closes (see `AddWindow`), so closing
/// the sheet doesn't start it over, as a real device could still use the code then. It stops once a
/// device connects or the session is gone.
extension DemoState {
    @MainActor
    fileprivate func connectTheNextDevice(through server: FakeServer, _ session: HotspotSession) {
        Task { [weak session] in
            var openFor = 0
            while true {
                try? await Task.sleep(for: .seconds(1))
                guard let session else { return }
                guard session.addWindowOpen, let ready = session.wireGuardReady else {
                    openFor = 0
                    continue
                }
                openFor += 1
                guard openFor >= connectsAfter else { continue }
                server.connected.insert(ready.address)
                server.endpoints[ready.address] = "172.20.10.4:51234"
                session.sampleTraffic()
                return
            }
        }
    }
}

/// The `guestEnds` demo's guest: after `connectsAfter` seconds the clock is at its end, and a round of
/// the watcher a demo doesn't have runs.
extension DemoState {
    @MainActor
    fileprivate func endTheGuest(_ session: HotspotSession, _ clock: DemoClock) {
        Task { [weak session, connectsAfter] in
            try? await Task.sleep(for: .seconds(connectsAfter))
            clock.now = DemoScenario.now.addingTimeInterval(3600)
            session?.watch()
        }
    }
}

/// The demo session's clock, which `makeSession` moves through the graph's recent history.
private final class DemoClock {
    var now = DemoScenario.now
}
#endif

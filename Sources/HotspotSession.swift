import Foundation
import Network

/// The WireGuard server as `HotspotSession` uses it. `WireGuardServer` is the real one, the tests have a fake.
@MainActor
protocol WireGuardServing: AnyObject {
    var running: Bool { get }
    /// Told as a run of the server ends, with its counters: the next run's start from zero.
    var onRunEnd: (@MainActor (StatsServerCounts) -> Void)? { get set }
    /// Listens on each of `hosts`. Applies the setup's devices as `setPeers` does, and is left
    /// stopped when they're refused. `wifi` is nil on the hotspot. With it, `hosts` is the iPhone's
    /// one address on that network, and the server takes and sends nothing once the permission runs out.
    func start(hosts: [String], setup: WireGuardSetup, dns: DNSChoice.Upstream, blockLocal: Bool, port: UInt16, wifi: WiFiPermission?) throws
    func stop()
    /// Moves a running server's Wi-Fi permission to `deadline`. Throws once it ran out.
    func renewWiFi(until deadline: ContinuousClock.Instant) throws
    /// Has a server started on a Wi-Fi network with a decision on its way out go by another from now
    /// on, see `EgressDecision`. A change of route takes it up to a second, so it isn't waited for:
    /// decisions are applied in the order given, and `done` gets why one was refused, nil when it wasn't.
    func setEgress(_ decision: EgressDecision, done: @escaping @MainActor (String?) -> Void)
    /// Listens on `hosts` instead, on the same port, and keeps every device's session (#219).
    func listen(on hosts: [String]) throws
    /// `blockLocal` keeps the devices out of the iPhone's local networks, see `LocalNetworks`.
    func setPeers(_ setup: WireGuardSetup, dns: DNSChoice.Upstream, blockLocal: Bool) throws
    /// Opens the config page to the devices on exactly `hosts`, see `ConfigPageServing.readyHosts`.
    /// A start opens it nowhere.
    func setPage(_ hosts: [String])
    /// The counters, the totals and each device's, only grow, across restarts. Which devices are
    /// connected, only while running, as of the server's last read of the handshakes: a second after
    /// a device's handshake at the soonest, and every 10 seconds (WireGuard/server.go).
    func snapshot() -> ServerSnapshot
    /// `snapshot()` after the server reads the handshakes again, so a device that has just connected
    /// is connected in it (#388).
    func freshSnapshot() -> ServerSnapshot
    func freeMemory()
    /// Measures the link of the device at `address` to this iPhone (#378). The result comes in the
    /// snapshot. While one runs on that device, another does nothing.
    func probe(_ address: String)
    /// Measures this iPhone's link to the internet with pings to `target` (#378), and returns the
    /// series' number, 0 when it can't start. The result comes in the snapshot. While one runs,
    /// another does nothing, and the running one's number comes back.
    @discardableResult func probeCarrier(_ target: String) -> Int
    /// Ends the carrier's running series alone, so a device's goes on. The last result stays.
    func stopCarrier()
    /// Ends the running measurements, the carrier's too. The last results stay.
    func stopProbes()
}

extension WireGuardServer: WireGuardServing {}

/// The config page as `HotspotSession` uses it. `ConfigPageServer` is the real one, the tests have a fake.
@MainActor
protocol ConfigPageServing: AnyObject {
    var respond: @MainActor (ConfigPage.Request, _ client: String, _ language: String) -> ConfigPage.Response { get set }
    /// Called when `readyHosts` changes.
    var onChange: @MainActor () -> Void { get set }
    var onFailure: @MainActor (Error) -> Void { get set }
    var onRefused: @MainActor (_ client: String) -> Void { get set }
    /// Started, and not failed or stopped since.
    var running: Bool { get }
    /// Taking connections.
    var listening: Bool { get }
    /// The addresses whose listener is taking connections.
    var readyHosts: [String] { get }
    func start(hosts: [String], port: UInt16)
    func stop()
}

extension ConfigPageServer: ConfigPageServing {}

/// The silent sound that keeps Tether running, see `KeepAlive` and `KeepAlivePolicy`.
@MainActor
protocol KeepAliveSound: AnyObject {
    /// Started and not stopped.
    var playing: Bool { get }
    /// Making its sound right now.
    var sounding: Bool { get }
    /// Whether a call, Siri or an alarm holds the audio now, or did since the last time this was
    /// asked. The second part counts a call that ended between two watcher rounds.
    func takeInterruption() -> Bool
    /// The calls that took the audio and the times the sound couldn't be played again, for
    /// `StatsRecorder`, which `onGaveUp` tells of the latter at once.
    var counts: SoundCounts { get }
    var onGaveUp: (@MainActor () -> Void)? { get set }
    func start()
    func stop()
}

/// What Tether does with the hotspot, its saved devices and the WireGuard server: start the server
/// and the config page when the hotspot appears, stop them when it goes, try again after a failure,
/// say why it isn't running, keep the sound playing for a while, and count the speeds. `Model` runs it on a timer
/// and shows it. Foundation only, with everything it talks to passed in, so `swift test` covers it.
@MainActor
final class HotspotSession {
    /// Called before anything below that the screen shows changes, as `@Published` does.
    var willChange: () -> Void = {}

    private(set) var running = false { willSet { willChange() } }
    /// Download and upload speed now, in bits per second. Zero until there are two samples to compare.
    private(set) var downSpeed = 0.0 { willSet { willChange() } }
    private(set) var upSpeed = 0.0 { willSet { willChange() } }
    let speedHistory = SpeedHistory()
    /// The graph on the open device screen (#382).
    let deviceSpeed = DeviceSpeed()
    /// The devices that have connected, in the order they first did.
    private(set) var wireGuardPeers: [WireGuardSetup.Peer] = [] { willSet { willChange() } }
    /// Behind the QR code in the Add a device sheet, see `WireGuardSetup.ready`. Only ever a saved one,
    /// and let in only while the add window is open, see `addWindowOpen`.
    private(set) var wireGuardReady: WireGuardSetup.Ready? { willSet { willChange() } }
    /// Why there's no QR code while the devices that have one still connect: making the next one couldn't be saved.
    private(set) var wireGuardReadyProblem: String? { willSet { willChange() } }
    /// Why the code for the next device can't be saved, logged once for each new reason.
    private var readyReason: String?
    /// The last reason WireGuard didn't start that went to the log, see `showProblem`.
    private var loggedProblem: String?
    /// A rename, removal, pause or resume that couldn't be saved, shown on that device's screen until a change saves.
    private(set) var wireGuardDeviceProblem: DeviceProblem? { willSet { willChange() } }
    /// The guests whose time was found up, which stays so whatever the clock does, see
    /// `expireGuests`. Their screens close.
    private(set) var timeUp: Set<WireGuardSetup.Peer.ID> = [] { willSet { willChange() } }
    /// A guest time that couldn't be saved (#525), under Keep this device until a pick saves. Its
    /// own, so a rename doesn't clear it.
    private(set) var guestProblem: DeviceProblem? { willSet { willChange() } }
    /// The guests removed at their time, for a note on Home until "Got it", see `WireGuardSetup.GuestNote`.
    private(set) var guestNote: WireGuardSetup.GuestNote? { willSet { willChange() } }
    /// `guestNote` as VoiceOver last heard it, see `announceGuestNote`.
    private var heardGuestNote: WireGuardSetup.GuestNote?
    /// Tells VoiceOver something that happened, set by `Model`.
    var announce: (String) -> Void = { _ in }
    /// Why WireGuard isn't running, shown on the main screen: the saved setup's problem from launch on,
    /// hotspot or not, or why the server didn't start on the hotspot.
    private(set) var wireGuardProblem: WireGuardProblem? { willSet { willChange() } }
    /// The tunnel addresses of the WireGuard devices that are connected. Read with every sample
    /// while the app is on screen. A paused device isn't, even with its tunnel up, see `unpaused`.
    private(set) var wireGuardConnected: Set<String> = [] { willSet { willChange() } }
    /// Each device's numbers by tunnel address, read with the speeds. With the hotspot off, what they used.
    private(set) var wireGuardPeerStats: [String: PeerStats] = [:] { willSet { willChange() } }
    /// Each device's link to this iPhone as last measured, by tunnel address, read with every sample
    /// on screen, see `measureLink` (#378).
    private(set) var linkQuality: [String: LinkQuality] = [:] { willSet { willChange() } }
    /// This iPhone's link to the internet as last measured, read with every sample on screen, see
    /// `measureCarrier` (#378).
    private(set) var carrierQuality = CarrierQuality() { willSet { willChange() } }
    /// The carrier was asked to be measured since Tether last came on screen, the server last started,
    /// or its card last came back, see `measureCarrier`.
    private var carrierAsked = false
    /// What the session knew as each series started, by the server's number for it, for
    /// `carrierQuality`: the server's result knows none of it. Only the running one's and the one's
    /// behind the numbers are kept.
    private var carrierKnew: [Int: CarrierQuality] = [:]
    /// The DNS server picked has no address to ping, as `measureCarrier` last found it: what the card
    /// shows in place of a result.
    private var carrierNoAddress: CarrierQuality?
    /// The address `measureCarrier` last asked to ping, nil for none, see `dnsChanged`.
    private var carrierTarget: String?
    /// A series may run: asked for, and no read since said it isn't measuring, see `homeInFront`.
    private var carrierRunning = false
    /// Local Network access is off, so the status card says devices can't connect, see `HomeStatus`.
    var localNetworkDenied: () -> Bool = { false }
    /// Home is in front: no sheet over it, like Settings, and no screen pushed on it, like a device's,
    /// see `MainView`. Only then the carrier's card shows. Going behind ends a series in flight, the
    /// carrier's alone, and Home measures again once it's back. One that ended stays.
    var homeInFront = true {
        didSet {
            guard !homeInFront, carrierRunning else { return }
            server.stopCarrier()
            carrierRunning = false
            carrierAsked = false
        }
    }
    /// The last config that knocked but no longer works, read with every sample, see `showsStaleConfig`.
    private(set) var staleConfig: StaleConfig? { willSet { willChange() } }
    /// Sharing stopped after a time with no device connected, by a Stop, or at low battery, until
    /// Tether is opened or Start Tether runs.
    private(set) var idleStopped: IdleStopped? { willSet { willChange() } }
    /// The last stop, for a note on Home until "Got it" (H3). It outlives `idleStopped`, which opening
    /// Tether clears, and a relaunch, see `LastStop`.
    private(set) var lastStop: LastStop? { willSet { willChange() } }
    /// Stop on a widget or in Control Center was pressed while Tether was open, where it does nothing
    /// (M11), for a note on Home until "Got it".
    private(set) var stopIgnored = false { willSet { willChange() } }
    /// The device Add a device gives a new config to (M1), from `openAddWindow(replacing:)` until the
    /// sheet closes: the code claimed meanwhile takes its place, see `WireGuardSetup.claimReady`.
    private(set) var replacing: WireGuardSetup.Peer.ID?
    /// `replacing` as the sheet opened, kept once its code is claimed: the window is still that
    /// device's. A guest's (#525) ends instead of going on to a new device, see `endGuestCode`.
    private var openedFor: WireGuardSetup.Peer.ID?
    /// The battery is at or below the stop level and not charging, as the last watcher round read it,
    /// for the main screen's line, see `stopAtLowBattery`.
    private(set) var belowBatteryStop: BelowBatteryStop? { willSet { willChange() } }
    /// Devices that came near or reached their data limit, for the notifications, the latest last.
    private(set) var limitAlerts: [LimitAlert] = [] { willSet { willChange() } }
    /// The HTTP proxy as saved: on or off, paused, its limit (#78). Nil until it's first turned on.
    private(set) var proxy: WireGuardSetup.Proxy? { willSet { willChange() } }
    /// The limit per month on everything through Tether as saved, nil for none (#512).
    private(set) var totalLimit: UInt64? { willSet { willChange() } }
    /// That limit is reached and not lifted, so nothing gets through for anyone, see `followTotalLimit`.
    private(set) var totalBlocked = false { willSet { willChange() } }
    /// What the server says about the proxy, read with the speeds, and by the watcher in the background.
    private(set) var proxyStats = ProxyStats() { willSet { willChange() } }
    /// The server's starts, for `ProxyStats.run`.
    private var serverRuns = 0
    /// Turning the proxy on or off couldn't be saved, until a turn saves.
    private(set) var proxyProblem: String? { willSet { willChange() } }
    /// The addresses on the hotspot that answer a knock and aren't on WireGuard or the proxy (#109),
    /// in address order. Only while sharing on screen, see `knockNeighbors`.
    private(set) var notUsingTether: [String] = [] { willSet { willChange() } }
    /// Who was connected at the last read, for the notifications: the sampler's on screen, the
    /// watcher's in the background. Nothing on screen shows the watcher's, so it isn't published.
    var connectedNow: Set<String> { sceneActive ? wireGuardConnected : watchedConnected }
    /// The hotspot is on and WireGuard runs. `running` alone is only the hotspot.
    var sharing: Bool { running && wireGuardProblem == nil }
    /// Only the on-screen sampler publishes connections and speeds, so it runs only while the app is on screen.
    /// False in a launch from a Shortcuts action, which happens in the background.
    var sceneActive: Bool
    /// In the background, not only off screen: Control Center or an alert makes Tether inactive
    /// while it is still visible. The idle and low battery stops wait for this (#311, #364).
    private(set) var inBackground: Bool
    /// CallKit has a call on. The keep-alive sound plays again right after a call starts, so it can't
    /// say so itself (#191).
    var callOn: () -> Bool = { false }
    /// False until Continue on the Local Network screen: a knock, or answering the iPhone's name, could
    /// make iOS ask before it.
    var localNetworkIntroduced: () -> Bool = { true }
    /// What happens to sharing, for `StatsRecorder`.
    var onStats: ((StatsEvent, StatsRound) -> Void)?
    /// Settings > Devices' choice, for `onStats`: which one, not its address, which `dns` has.
    var dnsChoice: () -> DNSChoice = { .default }
    /// The server's last read, kept for `onStats` whether or not anything on screen shows it.
    private var lastRead = ServerSnapshot()
    /// Who's connected was last read from a run that has ended since, so it says nothing of this one.
    private var connectedFromAnEndedRun = false

    private let devices: WireGuardDevices
    private let server: WireGuardServing
    private let keepAlive: KeepAliveSound
    private let page: ConfigPageServing
    private let hotspotAddress: () -> String?
    private let carrierIPv6Only: () -> Bool
    /// The setting in Settings > When to stop, read each round, so a change counts at once.
    private let idleStopAfter: () -> IdleStop.After
    /// Settings > When to stop > Stop sharing at low battery, read each round, like `idleStopAfter`.
    private let lowBatteryStop: () -> LowBatteryStop.Level
    /// What iOS says about the battery. `true` asks for monitoring, which iOS needs before it says
    /// anything, `false` turns it off again and reads nothing, so Never costs nothing.
    private let battery: (_ monitor: Bool) -> LowBatteryStop.Battery
    /// Settings > Devices: where the server sends lookups to its own address, the DNS server every
    /// config names, read for each start and change, see `dnsChanged`.
    private let dns: () -> DNSChoice.Upstream
    /// Settings: whether the devices are kept out of the iPhone's local networks, read with `dns`.
    private let blockLocal: () -> Bool
    /// What the server was last given of it, nil before the first start.
    private var blockedLocal: Bool?
    /// Where each device's data per month is saved, see `MonthlyUsage`. Nil keeps it in memory only.
    private let usageDefaults: UserDefaults?
    /// What each device used each day (#348), fed from `monthlyUsage`'s reads, see `recordHistory`.
    let usageHistory: UsageHistoryStore
    /// Where `lastStop` is saved. Nil keeps it in memory only.
    private let noteDefaults: UserDefaults?
    /// Where Settings saves its choices, which a restore writes (#372). In the app the same store as
    /// `usageDefaults`. Nil restores no settings.
    private let settingsDefaults: UserDefaults?
    /// The day the counts and the limits start over (#187), read each time they're used, so a change
    /// in Settings counts at once.
    private let resetDay: () -> ResetDay
    /// Follows a time zone change while Tether runs for days on the silent sound: `.current` is a
    /// snapshot from launch (#163).
    private let calendar: Calendar
    private var monthlyUsage: MonthlyUsage
    /// When it was last saved, and whether a read has changed it since.
    private var usageSavedAt: Date?
    private var usageUnsaved = false
    /// What the ready device used, by its id, until it's listed, see `recordHistory`.
    private var readyUsage: [WireGuardSetup.Peer.ID: TrafficTotals] = [:]
    /// When this run noted a restore applied, read one noted before, or last couldn't clear one, for
    /// `clearFinishedRestore`.
    private var restoreNotedAt: Date?
    private let now: () -> Date

    /// This session's clock, for what the screens say about it, like until when a pause lasts (#312).
    var clockNow: Date { now() }
    /// The day of `clockNow`, set by the sampler, so a screen worded by the day, like "Paused until
    /// tomorrow, 6:00 AM", is told at midnight when nothing else changes (#367).
    private var clockDay: Date? { willSet { willChange() } }
    /// mDNS for the iPhone's name on IPv6, see `HostName`. Nil gives the devices the address itself.
    private let hostName: HostNamePublishing?
    /// Whether the hotspot has had an IPv6 address before, see `HotspotAddressKeeper.hadIPv6`.
    private let hadIPv6: () -> Bool
    /// The ready code's key and the host of the config Add a device showed for it (the QR code and
    /// the shared file), so a device that connects with it is saved on the name, see `claimReady`.
    /// `mixed` once the sheet showed that code with an address too: the device may have scanned
    /// either, so it's saved on the address it reached, and its row asks for a new config after a change.
    private var codeGiven: (key: Data, host: String, mixed: Bool)?
    /// What the cellular interfaces have, like "pdp_ip0: IPv6, pdp_ip1: IPv4, data line: LTE", read for the log when the
    /// hotspot goes away (#191).
    private let cellular: @MainActor () -> String
    /// The data line's radio, see `RadioReading.dataRadio`, for the carrier's network (#378).
    private let radio: @MainActor () -> String?
    private let log: @MainActor (String) -> Void
    private let knocker: HotspotKnocker
    /// What the knocks found so far, see `HotspotNeighbors`.
    private var neighbors = HotspotNeighbors()
    /// Goes up with each `forgetNeighbors`, so a round that was still knocking then is dropped.
    private var knockRun = 0
    /// The round knocking now, cancelled with the list.
    private var knocking: Task<[HotspotKnock], Never>?

    // MARK: Wi-Fi mode, see WiFiMode.swift

    /// What Tether shares on: `.off` while `running` is false.
    private(set) var mode = SharingMode.off { willSet { willChange() } }
    /// What "Share over this Wi-Fi" can be offered for now, for `approveWiFi`. Nil without a usable
    /// network, with the hotspot on, and while one is approved.
    private(set) var wifiOffer: WiFiOffer? { willSet { willChange() } }
    /// Why the last approval ended by itself, until the next one or `dismissWiFiEnded`.
    private(set) var wifiEnded: WiFiEnd? { willSet { willChange() } }
    /// The longest the network goes unlooked at before an approval ends, two rounds of the watcher off
    /// screen. The server's permission lasts as long, see `checkWiFi`.
    static let wifiGap: Duration = .seconds(40)
    /// The network the person said yes to. Never saved, so a relaunch has none.
    private var wifiApproval: WiFiNetwork?
    private var wifiPath: WiFiPath?
    /// The network at the last look, with the hotspot off, and a number that goes up with each change
    /// of it and of the path, so a confirmation is for what was seen when it was asked.
    private var wifiSeen: WiFiNetwork?
    private var wifiObservation = 0
    private var wifiLooked: ContinuousClock.Instant
    private let wifiNetworks: () -> [WiFiNetwork]
    /// Counts the time asleep too.
    private let clock: () -> ContinuousClock.Instant

    // MARK: Cellular data on a Wi-Fi network (#507), see `checkCellular`

    /// Settings: use cellular data while sharing on a Wi-Fi network, off unless turned on.
    nonisolated static let useCellularKey = "sharing.wifiUseCellular"
    /// How long the server holds to a decision that isn't renewed, and how often it's looked at again
    /// while the switch is on, in the background too. Short, so a VPN that came on unnoticed, or a
    /// suspended Tether, doesn't go on around it for long.
    static let egressLease: Duration = .seconds(6)
    static let cellularCheck: Duration = .seconds(2)
    /// Where the running server's own connections go and why, for the screens.
    private(set) var cellularUse = CellularUse.off { willSet { willChange() } }
    /// `checkCellular` is wanted every `cellularCheck`: sharing on a Wi-Fi network with the switch on.
    private(set) var watchesCellular = false {
        didSet { if watchesCellular != oldValue { onCellularWatch(watchesCellular) } }
    }
    /// Told when `watchesCellular` changes, see `Model`.
    var onCellularWatch: (Bool) -> Void = { _ in }
    private let useCellular: () -> Bool
    private let pinReading: () -> Interfaces.PinReading
    /// The line that carries cellular data, as iOS names it. Never logged.
    private let dataLine: () -> String?
    private var cellularInterface: UInt32?
    /// The data line while pinned.
    private var pinnedLine: String?
    /// The server's run and the last decision's number, see `EgressDecision`.
    private var egressRun: UInt64 = 0
    private var egressGeneration: UInt64 = 0
    /// The last decision that pinned this run, until the server says it went by a later one.
    private var pinGeneration: UInt64?

    /// When the hotspot went away, or Tether was last on screen since. Nil while the hotspot is on.
    /// A launch starts long past, so only opening Tether or Start Tether (`wake`) gives it the 10
    /// minutes. "Is Tether Sharing?" launches Tether in the background too, and only reports.
    private var waitingSince: Date? = .distantPast
    private var idleStop = IdleStop()
    /// The proxy's bytes at the last idle check, see `stopWhenIdle`.
    private var idleProxyTraffic: TrafficTotals?
    private var sampler = TrafficSampler()
    /// When each device last sent anything, for the config page (#63). Not published: it changes
    /// with every keepalive, and only the page reads it (#166).
    private var activity = PeerActivity()
    /// Who was connected at the watcher's last read in the background, see `readInBackground`.
    private var watchedConnected: Set<String> = []
    /// Whose tunnel was up at the last read, the sampler's or the watcher's, paused devices too, so a
    /// resume shows at once.
    private var tunnelsUp: Set<String> = []
    /// The one address `hotspotAddress` picked when the server started. The others come from it,
    /// see `boundHosts`.
    private var boundHost: String?
    /// The last reason `listenToo` couldn't listen on a new IPv6 address, so a retry every round logs it once.
    private var listenFailure: String?
    /// The carrier gives this iPhone IPv6 only, see `deviceHost`.
    private var onIPv6OnlyCarrier: Bool { willSet { willChange() } }
    /// Why the saved setup can't be used, see `checkSetup`.
    private var setupProblem: WireGuardProblem?
    /// Why the server didn't start on the hotspot. It goes with the hotspot.
    private var startProblem: WireGuardProblem?
    /// What the config page answers, see `pageResponse`.
    private var pageHandler = ConfigPageHandler()
    /// Clients the page refused that are in the log already, see `pageRefused`.
    private var refusedClients: Set<String> = []
    /// When the code behind Add a device works, by the clock, see `addWindowOpen`.
    private var addWindow = AddWindow()
    /// How many reads of the server's counters were counted, see `readServer`.
    private var usageReads = 0
    /// The ready device is on the server: the add window was open at the last `followAddWindow()`.
    private var readyLetIn = false
    /// The interface the iPhone's internet goes out through when it's a VPN's, like utun5, nil when
    /// it isn't, see `Interfaces.internetVPN`. Read each round and when the network changes.
    private(set) var vpnInterface: String? { willSet { willChange() } }
    /// Settings > Only share through a VPN is on and no VPN carries the internet, so the server lets
    /// no device through, nor the proxy, see `serverSetup`. Nothing saved changes: they're let through
    /// again as they were once a VPN is on.
    private(set) var blockedWithoutVPN = false { willSet { willChange() } }
    /// With no VPN: the one family a tunnel carries while the other goes around it, so the screen can
    /// say why the VPN doesn't count (#334). See `Interfaces.onlyFamily`.
    private(set) var vpnOnlyFamily: Interfaces.Family? { willSet { willChange() } }
    /// The last check's word on IPv6 having no route while a VPN carries IPv4 (#473), logged when it changes.
    private var vpnNoIPv6Route: Interfaces.NoIPv6Route?
    private let internetVPN: () -> Interfaces.Reading
    /// The VPN the route to an address goes through, see `Interfaces.vpn(toward:)`.
    private let vpnToward: (String) -> String?
    /// The internet's route leaves from this iPhone's address there, see `Interfaces.internetLeaves`.
    private let internetLeaves: (String) -> Bool
    /// Sharing on a Wi-Fi network while the iPhone's own internet goes out over it, so the devices'
    /// does too, not over cellular. Not while cellular data takes theirs off that route (#507),
    /// nor while they're kept out.
    var internetOverWiFi: Bool { routeOverWiFi && !keptOut && !cellularUse.leavesItsRoute }
    /// The iPhone's own route alone, read with `checkVPN` and when sharing starts or stops.
    private var routeOverWiFi = false { willSet { willChange() } }
    /// `checkVPN` ran once, so `vpnInterface` is a reading and not the nil it starts as.
    private var vpnRead = false
    /// Settings > Only share through a VPN, read each time, like the idle stop.
    nonisolated static let onlyThroughVPNKey = "sharing.onlyThroughVPN"
    /// The switch as `checkVPN` last read it, so it knows when it was turned on. Nil before the first read.
    private var onlyThroughVPNWas: Bool?
    private let onlyThroughVPN: () -> Bool

    init(devices: WireGuardDevices, server: WireGuardServing, keepAlive: KeepAliveSound, page: ConfigPageServing,
         sceneActive: Bool, inBackground: Bool? = nil, hotspotAddress: @escaping () -> String?, carrierIPv6Only: @escaping () -> Bool = { false },
         idleStopAfter: @escaping () -> IdleStop.After = { .never },
         lowBatteryStop: @escaping () -> LowBatteryStop.Level = { .never },
         battery: @escaping (_ monitor: Bool) -> LowBatteryStop.Battery = { _ in .unknown },
         dns: @escaping () -> DNSChoice.Upstream = { DNSChoice.defaultUpstream },
         blockLocal: @escaping () -> Bool = { false },
         usageDefaults: UserDefaults? = nil, usageHistory: UsageHistoryStore = UsageHistoryStore(url: nil),
         noteDefaults: UserDefaults? = nil, settingsDefaults: UserDefaults? = nil,
         calendar: Calendar = .autoupdatingCurrent, now: @escaping () -> Date = Date.init,
         resetDay: @escaping () -> ResetDay = { .default }, hostName: HostNamePublishing? = nil,
         hadIPv6: @escaping () -> Bool = { false }, cellular: @escaping @MainActor () -> String = { "" },
         radio: @escaping @MainActor () -> String? = { nil }, knocker: HotspotKnocker = NetworkKnocker(),
         internetVPN: @escaping () -> Interfaces.Reading = { Interfaces.Reading() }, vpnToward: @escaping (String) -> String? = { _ in nil }, internetLeaves: @escaping (String) -> Bool = { _ in false }, onlyThroughVPN: @escaping () -> Bool = { false },
         useCellular: @escaping () -> Bool = { false }, pinReading: @escaping () -> Interfaces.PinReading = { .unknown },
         dataLine: @escaping () -> String? = { nil },
         wifiNetworks: @escaping () -> [WiFiNetwork] = { [] }, clock: @escaping () -> ContinuousClock.Instant = { .now },
         log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.devices = devices
        self.server = server
        self.keepAlive = keepAlive
        self.page = page
        self.sceneActive = sceneActive
        self.inBackground = inBackground ?? !sceneActive
        self.hotspotAddress = hotspotAddress
        self.carrierIPv6Only = carrierIPv6Only
        self.blockLocal = blockLocal
        self.idleStopAfter = idleStopAfter
        self.lowBatteryStop = lowBatteryStop
        self.battery = battery
        self.dns = dns
        self.usageDefaults = usageDefaults
        self.usageHistory = usageHistory
        self.noteDefaults = noteDefaults
        self.settingsDefaults = settingsDefaults
        lastStop = noteDefaults.flatMap(LastStop.load)
        self.calendar = calendar
        self.resetDay = resetDay
        self.internetVPN = internetVPN
        self.vpnToward = vpnToward
        self.internetLeaves = internetLeaves
        self.onlyThroughVPN = onlyThroughVPN
        self.useCellular = useCellular
        self.pinReading = pinReading
        self.dataLine = dataLine
        self.wifiNetworks = wifiNetworks
        self.clock = clock
        wifiLooked = clock()
        monthlyUsage = usageDefaults.map { MonthlyUsage.load(from: $0, resetDay: resetDay()) } ?? MonthlyUsage(resetDay: resetDay())
        onIPv6OnlyCarrier = carrierIPv6Only()
        self.now = now
        self.hostName = hostName
        self.hadIPv6 = hadIPv6
        self.cellular = cellular
        self.radio = radio
        self.knocker = knocker
        self.log = log
        // A device on the name says something else once mDNS fails or answers again, see `newConfig`.
        hostName?.onChange = { [weak self] in self?.willChange() }
        checkPendingRestore() // before anything reads the settings or the marks
        publishSetup()
        followTotalLimit()
        showSetupProblem() // from launch, before any device joins the hotspot
        page.respond = { [weak self] request, client, language in self?.pageResponse(request, from: client, language: language) ?? ConfigPage.notFound }
        page.onChange = { [weak self] in self?.pageChanged() }
        page.onFailure = { [weak self] error in self?.pageFailed(error) }
        page.onRefused = { [weak self] client in self?.pageRefused(client) }
        server.onRunEnd = { [weak self] counts in
            guard let self else { return }
            // Stopped, it reports what it carried to the last byte, and no diagnostics.
            lastRead = self.server.snapshot()
            connectedFromAnEndedRun = true
            tell(.runEnded(counts))
        }
        keepAlive.onGaveUp = { [weak self] in self?.tell(.round) }
    }

    private func tell(_ event: StatsEvent) {
        guard let onStats else { return }
        let peers = totalBlocked ? [] : notifiedPeers // none of them can drop or connect
        var connected: Set<WireGuardSetup.Peer.ID> = []
        if event == .round, sharing, !connectedFromAnEndedRun {
            let now = connectedNow
            connected = Set(peers.filter { now.contains($0.address) }.map(\.id))
        }
        onStats(event, StatsRound(now: now(), devices: Set(peers.map(\.id)), connected: connected, inBackground: inBackground,
                                  onCall: callOn(), keptOut: blockedWithoutVPN, ipv6Only: onIPv6OnlyCarrier, vpnRule: onlyThroughVPN(),
                                  dns: .init(dnsChoice()), sound: keepAlive.counts, server: .init(lastRead.diagnostics),
                                  traffic: lastRead.totals.total, proxyTraffic: lastRead.proxy.traffic.total))
    }

    /// The first few, so a Mac outside the expected /64 shows in the log (#159), and a scan from the
    /// internet doesn't fill it.
    private func pageRefused(_ client: String) {
        guard refusedClients.count < 10, refusedClients.insert(client).inserted else { return }
        log("Config page: refused \(client), not on the hotspot")
    }

    /// One round of the watcher in `Model`.
    func watch() {
        syncWithHotspot()
        // On screen the sampler does this every second.
        if !sceneActive { readInBackground() }
        seedTotalUsage()
        // Also with the hotspot off, so a device paused at its limit connects again when the count resets.
        checkLimits()
        tell(.round) // before a stop below, which forgets who was connected
        stopWhenIdle()
        stopAtLowBattery()
        clearFinishedRestore()
        let unreadable = usageHistory.unreadable
        usageHistory.saveIfDue(at: now(), in: calendar.timeZone) // also with nothing new, for a save that failed
        // It was read at last: a device's screen that's open still says it can't be.
        if unreadable && !usageHistory.unreadable { willChange() }
    }

    /// The hotspot interface exists only while Personal Hotspot is on. This starts WireGuard when
    /// it appears and stops it when it goes away or changes, so it never listens anywhere else.
    func syncWithHotspot() {
        defer {
            followHostName()
            checkInternetRoute() // after a start, which this may have been
        }
        checkWiFi() // before anything here can reconfigure a server on a Wi-Fi network
        checkSetup()
        if !server.running { followSchedules() } // before a start
        // Before a start, which lets in what `serverSetup` says. Off screen with the switch off nothing
        // hangs on it, and `Model` still hears of a change from NWPathMonitor, so the round skips it,
        // unless they're still kept out: the switch counts as on until the Keychain says, see `KeptChoices`.
        if !vpnRead || sceneActive || blockedWithoutVPN || onlyThroughVPN() { checkVPN() } else { checkCellular() }
        followAddWindow()
        let ipv6Only = carrierIPv6Only()
        if ipv6Only != onIPv6OnlyCarrier { onIPv6OnlyCarrier = ipv6Only }
        let hotspot = hotspotAddress()
        if hotspot != nil {
            // The hotspot takes over, so how Wi-Fi sharing ended before is old news.
            if wifiEnded != .hotspot { dismissWiFiEnded() }
            endWiFi(.hotspot)
        }
        if running, mode == .hotspot, hotspot != boundHost, !listenToo(on: hotspot) {
            let cellular = cellular()
            log("hotspot address gone or changed, stopping" + (cellular.isEmpty ? "" : " (\(cellular))"))
            stopSharing()
            tell(.hotspotLost)
        }
        // A WireGuard start that failed (keys locked after a restart, say) is tried again here.
        if running, !server.running, let boundHost { startWireGuard(on: boundHost) }
        followLocalNetworks()
        // And a page that failed: the address may not have been ready for it yet.
        if running, mode == .hotspot, server.running, !page.running { page.start(hosts: boundHosts, port: ConfigPage.port) }
        // Stopped while idle, it waits to be opened, hotspot or not. An approved Wi-Fi network keeps
        // the sound on as the hotspot does.
        keepAliveWhileSharing(hotspot: (hotspot != nil || wifiApproval != nil) && idleStopped == nil)
        guard !running, idleStopped == nil, let host = hotspot ?? wifiApproval?.address else { return }
        log("binding to \(host)")
        mode = wifiApproval.map(SharingMode.wifi) ?? .hotspot
        boundHost = host
        startWireGuard(on: host)
        guard mode != .off else { return }
        // A restart (hotspot address change) never passes through running == false in the
        // sampler, so start the session's counters afresh here.
        sampler.reset()
        speedHistory.reset()
        deviceSpeed.reset()
        downSpeed = 0
        upSpeed = 0
        running = true
    }

    /// On a carrier that gives the iPhone IPv6 only, the hotspot comes back with 172.20.10.1 before
    /// its IPv6 address. Listening there too, on the same port, keeps the devices' sessions, where a
    /// restart dropped them all a second time (#219). Says whether this handled the change. Anything
    /// else, an address gone or a new IPv6 prefix, restarts.
    private func listenToo(on hotspot: String?) -> Bool {
        guard let hotspot, hotspot.contains(":"), let boundHost, !boundHost.contains(":"), server.running else { return false }
        let hosts = Self.hosts(for: hotspot)
        do {
            try server.listen(on: hosts)
        } catch {
            // A new IPv6 address can't take a socket for a moment. A restart would fail on it too and
            // drop every device, so the server keeps 172.20.10.1 and the next round tries again.
            let failure = "WireGuard: can't listen on \(hotspot) yet, tries again: \(error)"
            if failure != listenFailure { log(failure) }
            listenFailure = failure
            return true
        }
        listenFailure = nil
        willChange() // the QR code and the page's addresses follow the new address
        self.boundHost = hotspot
        page.start(hosts: hosts, port: ConfigPage.port)
        log("WireGuard on \(hosts.joined(separator: " and ")) port \(WireGuardSetup.port), the devices keep their sessions")
        publishSetup()
        return true
    }

    private func stopSharing() {
        server.stop()
        page.stop()
        pageHandler.forget()
        // No tunnel is up on a stopped server. Before the count below, whose limits can end a timed pause
        // and publish who is connected, and before a pause or resume ahead of the next read does.
        tunnelsUp = []
        // What the devices used since the last read: a stopped server still reports what it carried.
        lastRead = server.snapshot()
        countUsage(lastRead)
        saveUsage()
        running = false
        startProblem = nil // the next hotspot gets a new try
        showProblem()
        followHostName() // now, not next round: after an idle stop iOS may suspend Tether first
        forgetCellular()
        mode = .off // last: what's counted above must still see a Wi-Fi network's setup, with no proxy
        checkInternetRoute()
    }

    // MARK: Sharing on a Wi-Fi network

    private var onWiFi: Bool { if case .wifi = mode { true } else { false } }

    /// The Wi-Fi network as the path monitor sees it, nil without one, see `Model`. Any change ends
    /// an approval, for good.
    func wifiPathChanged(_ path: WiFiPath?) {
        if path != wifiPath {
            wifiPath = path
            wifiObservation += 1
            endWiFi(.networkChanged)
        }
        checkWiFi() // an equal report can be for another network, see `WiFiNetwork.linkLocal`
    }

    /// "Share over this Wi-Fi", confirmed for `offer`. Refused, false, when what was offered isn't
    /// what's there now.
    @discardableResult
    func approveWiFi(_ offer: WiFiOffer) -> Bool {
        checkWiFi()
        guard offer == wifiOffer else { return false }
        wifiApproval = offer.network
        wifiOffer = nil
        wifiEnded = nil
        dismissStopIgnored() // it says to turn off the hotspot
        log("sharing on the Wi-Fi network turned on")
        forgetAddWindow()
        wake(byYou: true)
        return true
    }

    /// Stop in Tether while sharing on a Wi-Fi network: there's no hotspot to turn off instead.
    func stopWiFi() {
        guard wifiApproval != nil else { return }
        wifiApproval = nil
        wifiEnded = nil
        log("sharing on the Wi-Fi network stopped in Tether")
        if running {
            stopSharing()
            tell(.stopped(.byYou))
        }
        forgetAddWindow()
        syncWithHotspot()
    }

    /// What goes in a device's Endpoint while sharing on a Wi-Fi network, nil otherwise.
    var wifiEndpoint: String? {
        if case let .wifi(network) = mode { Hotspot.withPort(network.address, WireGuardSetup.port) } else { nil }
    }

    /// The same with the iPhone's name, which does for the hotspot too, while it's answered.
    var wifiNameEndpoint: String? { wifiName.map { Hotspot.withPort($0, WireGuardSetup.port) } }

    /// The device's config has the iPhone's name, so it needs no change for Wi-Fi or the hotspot.
    func usesName(_ peer: WireGuardSetup.Peer) -> Bool { peer.host != nil && peer.host == name }

    /// And what goes back there for the hotspot: where the device's config pointed there. A device added
    /// over Wi-Fi was never there, so it gets the usual one.
    func hotspotEndpoint(of peer: WireGuardSetup.Peer) -> String {
        peer.onHotspot.map { Hotspot.withPort($0, WireGuardSetup.port) } ?? usualHotspotEndpoint
    }

    /// What a new config would name on the hotspot: the iPhone's name on a carrier that gives it IPv6
    /// only, where a Mac, an iPhone or an iPad gets no IPv4, see `deviceHost`.
    var usualHotspotEndpoint: String {
        Hotspot.withPort((onIPv6OnlyCarrier ? name : nil) ?? Hotspot.host, WireGuardSetup.port)
    }

    func dismissWiFiEnded() {
        if wifiEnded != nil { wifiEnded = nil }
    }

    /// A Stop from a widget, Control Center or Shortcuts works with Tether on screen too, see `stopNow`.
    var stopsOnScreen: Bool { wifiApproval != nil }

    /// The chosen DNS server is on the Wi-Fi network, approved or offered, so the default is used
    /// there instead, see `serverDNS`.
    var wifiSkipsDNS: Bool { (wifiApproval ?? wifiOffer?.network).map { Self.isOn($0, dns()) } ?? false }

    /// Looks at the Wi-Fi network again: ends an approval that no longer holds, gives the server's
    /// permission more time, and says what can be offered. Each round and sample, and before anything
    /// that can reconfigure the server, so a server on a network left while Tether was suspended is
    /// never told anything.
    private func checkWiFi() {
        let now = clock()
        // Unwatched for this long, it can be another network that gives the iPhone the same address.
        let unwatched = now - wifiLooked > Self.wifiGap
        wifiLooked = now
        if unwatched {
            wifiObservation += 1
            endWiFi(.interrupted)
        }
        let network = wifiPath.flatMap { Interfaces.wifi(at: $0.index, in: wifiNetworks()) }
        let hotspot = network == nil && wifiApproval == nil ? nil : hotspotAddress()
        if hotspot != nil {
            endWiFi(.hotspot)
        } else if let wifiApproval, network != wifiApproval {
            // With the same path and link-local address it's the same network: with another address,
            // the devices only need that one.
            let moved = network.map { $0.address != wifiApproval.address && $0.linkLocal == wifiApproval.linkLocal } == true
            endWiFi(moved ? .addressChanged : .networkChanged)
        } else if wifiApproval != nil, onWiFi, server.running {
            do {
                try server.renewWiFi(until: now + Self.wifiGap)
            } catch {
                log("Wi-Fi: \(error)")
                endWiFi(.interrupted)
            }
        }
        let seen = hotspot == nil ? network : nil
        if seen != wifiSeen {
            wifiSeen = seen
            wifiObservation += 1
        }
        let offer = wifiApproval == nil ? seen.map { WiFiOffer(network: $0, observation: wifiObservation) } : nil
        if offer != wifiOffer { wifiOffer = offer }
    }

    /// The approval goes by itself: only `approveWiFi` makes another one.
    private func endWiFi(_ why: WiFiEnd) {
        guard wifiApproval != nil else { return }
        wifiApproval = nil // first: stopping comes back here, see `applyPeers`
        wifiEnded = why
        log("sharing on the Wi-Fi network ended: \(why)")
        if onWiFi, running {
            stopSharing()
            tell(.hotspotLost)
        } else if onWiFi {
            mode = .off
        }
        forgetAddWindow()
    }

    // MARK: Cellular data on a Wi-Fi network (#507)

    /// The cellular interface as the cellular path monitor sees it, nil without one, see `Model`.
    func cellularPathChanged(_ interface: UInt32?) {
        cellularInterface = interface
        checkCellular()
    }

    /// Reads where the server's own connections should go on a Wi-Fi network and tells a running
    /// server, which holds to it for `egressLease`: at each event that can change it, and every
    /// `cellularCheck` while the switch is on. A start takes the first decision with it.
    func checkCellular() {
        // Off, and the server never told otherwise: it hears nothing, as without the switch.
        guard useCellular() || cellularUse != .off else { return }
        checkWiFi() // a server on a network left meanwhile is told nothing
        guard onWiFi, running, server.running else { return forgetCellular() }
        let at = clock() // from before the reading, so a suspension after it doesn't make it last longer
        let use = cellularUseNow()
        let line = line(of: use)
        // A SIM swap that keeps the interface's index is the same route to the server, which would go
        // on with the old line's connections: blocked first, it ends them.
        let swapped = use == cellularUse && line != pinnedLine
        // Nor does the server see a VPN found only now, as it follows the iPhone's route either way: what
        // was opened before can be on the Wi-Fi, around the VPN.
        let foundVPN = use == .vpn && (cellularUse == .unknownVPN || cellularUse == .off)
        pinnedLine = line
        decided(use)
        if swapped {
            log("cellular data: the data line changed, opening connections again")
        }
        if swapped || foundVPN { send(.blocked, at: at) }
        send(use.route, at: at)
    }

    private func cellularUseNow() -> CellularUse {
        CellularUse(onWiFi: onWiFi, useCellular: useCellular(), onlyThroughVPN: onlyThroughVPN(), vpn: pinReading, cellular: cellularInterface)
    }

    private func line(of use: CellularUse) -> String? {
        if case .cellular = use { dataLine() } else { nil }
    }

    /// The server goes by `use` from now on.
    private func decided(_ use: CellularUse) {
        if use != cellularUse {
            log("cellular data: \(use.logText)")
            cellularUse = use
        }
        watchesCellular = onWiFi && useCellular()
    }

    private func forgetCellular() {
        if cellularUse != .off { cellularUse = .off }
        pinnedLine = nil
        pinGeneration = nil
        watchesCellular = false
    }

    private func egressDecision(_ route: EgressRoute, at: ContinuousClock.Instant) -> EgressDecision {
        egressGeneration += 1
        if case .pin = route { pinGeneration = egressGeneration }
        return EgressDecision(run: egressRun, generation: egressGeneration, route: route,
                              deadline: route == .off ? nil : at + Self.egressLease)
    }

    private func send(_ route: EgressRoute, at: ContinuousClock.Instant) {
        let decision = egressDecision(route, at: at)
        server.setEgress(decision) { [weak self] refusal in
            if let refusal { self?.egressRefused(refusal, run: decision.run) } else { self?.egressTaken(decision) }
        }
    }

    /// The server goes by `decision` now, so who waited for it to leave cellular data gets through.
    private func egressTaken(_ decision: EgressDecision) {
        guard decision.run == egressRun, let pinGeneration, decision.generation > pinGeneration else { return }
        let waited = waitsForRoute
        self.pinGeneration = nil
        if waited, server.running { wireGuardPeersChanged() }
    }

    /// Only share through a VPN is on, and the server may still go by cellular data, around the VPN.
    private var waitsForRoute: Bool { pinGeneration != nil && onlyThroughVPN() }

    /// A refused decision can leave the server going the old way, so it starts again, with a new one.
    private func egressRefused(_ refusal: String, run: UInt64) {
        // A run that has ended since took its refusal with it.
        guard run == egressRun, onWiFi, running, server.running, let boundHost else { return }
        log("cellular data: the server refused a change, starting it again: \(refusal)")
        server.stop()
        startWireGuard(on: boundHost)
    }

    /// A code made in one mode never works in the next, nor does a replacement carry over: an open
    /// sheet gets a new code, a closed window stays closed. Devices already added keep theirs.
    private func forgetAddWindow() {
        // A sheet giving a guest a new config gets no code for a new device instead (#525).
        if isGuest(openedFor) { return endGuestCode() }
        replacing = nil
        codeGiven = nil
        readyLetIn = false
        pageHandler.forget()
        addWindow.forget()
        followAddWindow()
    }

    /// The DNS choice as the server gets it: on a Wi-Fi network, the default when the chosen one is
    /// on it. Go refuses a server there by any route too.
    private var serverDNS: DNSChoice.Upstream {
        let chosen = dns()
        if case let .wifi(network) = mode, Self.isOn(network, chosen) { return DNSChoice.defaultUpstream }
        return chosen
    }

    private static func isOn(_ network: WiFiNetwork, _ dns: DNSChoice.Upstream) -> Bool {
        switch dns {
        case .servers(let servers): servers.contains(where: network.contains)
        case .doh(let url): url.host().map(network.contains) ?? false
        }
    }

    /// Stops sharing once no device has been connected in the background for the set time, see
    /// `IdleStop`, and lets iOS suspend Tether at once, with no 10 minutes' wait. Opening Tether or
    /// Start Tether shares again, see `wake`.
    private func stopWhenIdle() {
        let after = idleStopAfter()
        let now = self.now()
        // A device on the proxy is using Tether too, but not one a paused proxy answers with 403. Only
        // data through it since the last check counts, not a connection open now: a Mac can hold a
        // tunnel open for push with nothing through it for hours (#286).
        // Nor one the proxy refuses for want of a VPN or at the total limit. On a Wi-Fi network there's no proxy.
        let proxyMoved = !onWiFi && proxy?.paused == nil && !keptOut && (idleProxyTraffic.map { $0 != proxyStats.traffic } ?? false)
        idleProxyTraffic = proxyStats.traffic
        // A device paused for a set time with its tunnel up comes back when the time is up (#312), so it
        // counts as a connected one, and so does the proxy, on and paused for a set time: a paused proxy
        // shows no data, so who waits for it can't be told. Not one paused by you or at its limit, nor
        // a pause past its end that couldn't be saved as ended, which would hold sharing on for ever.
        let pending = { (pause: WireGuardSetup.Pause?) in pause?.until.map { $0 > now } ?? false }
        // Under the total's block nobody comes back when their own pause ends.
        let waiting = !totalBlocked && (currentPeers.contains { pending($0.paused) && tunnelsUp.contains($0.address) }
            || !onWiFi && devices.setup.proxy.map { $0.on && pending($0.paused) } ?? false)
        let connected = !connectedNow.isEmpty || proxyMoved || waiting
        guard idleStop.check(sharing: sharing, connected: connected, onScreen: !inBackground, after: after, now: now) else {
            return
        }
        log("no device connected for \(Copy.inEnglish { after.spelledOut }), stopping until Tether is opened")
        stop(IdleStopped(at: now, after: after))
    }

    /// Stops sharing at or below the battery level while not charging, see `LowBatteryStop`. Only in
    /// the background, like the idle stop: on screen the main screen says it will stop on leaving.
    /// Opening Tether shares again, see `wake`.
    private func stopAtLowBattery() {
        let below = readBelowBatteryStop()
        if below != belowBatteryStop { belowBatteryStop = below }
        guard let below, sharing, inBackground, idleStopped == nil else { return }
        log("\(below.logText), stopping until Tether is opened")
        stop(IdleStopped(at: now(), after: idleStopAfter(), lowBattery: below.level, batteryPercent: below.percent))
    }

    /// The battery now, against the level. Nil at Never, while charging, or when iOS can't say.
    private func readBelowBatteryStop() -> BelowBatteryStop? {
        let level = lowBatteryStop()
        let reading = battery(level != .never)
        guard LowBatteryStop.low(reading, at: level), let percent = reading.percent else { return nil }
        return BelowBatteryStop(percent: percent, level: level)
    }

    /// Start Tether below the battery level, not charging, with Tether in the background: it would
    /// share, and the next round stop again, so the action says why instead (#311). At When unplugged
    /// (#362) it shares once charging, from an automation on When Charger Is Connected, say. On
    /// screen, even behind Siri or Control Center, nothing stops, so it isn't refused. Read now: a
    /// launch for the action has had no round.
    var startRefusedAtLowBattery: Bool { inBackground && readBelowBatteryStop() != nil }

    /// Start Tether, refused as `startRefusedAtLowBattery` says. A session still sharing, the battery
    /// gone below the level since the last round, stops now as that round would, so the action's
    /// reply that sharing stopped is true. The reading it was refused for, nil when it wasn't.
    /// A refusal waits `settle` and reads again first: a charger automation can resume a suspended
    /// Tether before iOS has told it the charger is in (#362).
    func refuseStartAtLowBattery(
        settle: @MainActor () async -> Void = { try? await Task.sleep(for: .seconds(1)) }
    ) async -> BelowBatteryStop? {
        guard startRefusedAtLowBattery else { return nil }
        await settle()
        guard startRefusedAtLowBattery else {
            log("Start Tether: charging on a second reading")
            return nil
        }
        stopAtLowBattery()
        // A refusal on a reading iOS hasn't updated yet would be silent otherwise (#362).
        if let below = belowBatteryStop { log("Start Tether refused: \(below.logText)") }
        return belowBatteryStop
    }

    /// Plays the silent sound while the hotspot is on, and for a while after it goes, see
    /// `KeepAlivePolicy`. Once it stops, iOS suspends Tether, and it starts again when opened.
    private func keepAliveWhileSharing(hotspot: Bool) {
        let now = self.now()
        // On screen the wait keeps starting again, so the sound never stops there, and the 10 minutes
        // run from leaving the screen, to turn on Personal Hotspot in Settings, say.
        // A call can take the hotspot away for as long as it lasts, so the 10 minutes run from its
        // end too. Before, a long call left Tether suspended and its devices cut off until someone
        // opened it (#191). Not after an idle stop, which means to stop.
        let call = (keepAlive.takeInterruption() || keepAlive.playing && callOn()) && idleStopped == nil
        if hotspot { waitingSince = nil } else if sceneActive || call || waitingSince == nil { waitingSince = now }
        let plays = KeepAlivePolicy.plays(waitingSince: waitingSince, now: now)
        if plays { keepAlive.start() } else if keepAlive.playing {
            log("no hotspot for 10 minutes, letting iOS suspend Tether until it's opened")
            keepAlive.stop()
        }
    }

    /// Reads the saved setup until it can, and says why it can't. On every watcher round, hotspot
    /// or not: without the setup there's no QR code to add a device with either.
    private func checkSetup() {
        if !devices.loaded, !devices.needsReset {
            devices.load() // the Keychain can be locked until the first unlock after a restart
            if devices.loaded {
                readyLetIn = false // a code read from the store is replaced before it's let in, see followAddWindow
                checkPendingRestore() // before this round's start
                publishSetup() // not every round while it's locked, which redraws the screen
            }
        } else if devices.prepareReady() { // a QR code that couldn't be saved before
            wireGuardPeersChanged()
        } else {
            publishReadyProblem() // a retry that failed, maybe for another reason
        }
        showSetupProblem()
    }

    private func showSetupProblem() {
        setupProblem = devices.loadError.map(Self.problem(with:))
        showProblem(because: devices.loadError)
    }

    /// If WireGuard can't start, the problem shows on the main screen. The watcher tries again on
    /// its next round.
    private func startWireGuard(on host: String) {
        guard devices.loaded else { return } // the setup's problem shows already
        checkWiFi()
        guard mode != .off else { return } // the Wi-Fi approval ended just now
        let hosts = Self.hosts(for: host)
        followTotalLimit() // a start lets nothing through at the total limit
        pinGeneration = nil // the run that was pinned ends with this start
        do {
            let (setup, dns, blockLocal) = (setupToSend(), serverDNS, applyBlockLocal())
            // From the check, not from now: iOS can suspend Tether in between and wake it on another network.
            var wifi: WiFiPermission?
            var use = CellularUse.off
            if case let .wifi(network) = mode {
                let at = clock()
                use = cellularUseNow()
                pinnedLine = line(of: use)
                egressRun += 1
                wifi = WiFiPermission(network: network, deadline: wifiLooked + Self.wifiGap, egress: egressDecision(use.route, at: at))
            }
            try server.start(hosts: hosts, setup: setup, dns: dns, blockLocal: blockLocal, port: WireGuardSetup.port, wifi: wifi)
            serverRuns += 1
            sentSetup = setup // or lifting a block this start had would look like no change
            carrierAsked = false // a new server has measured nothing
            carrierKnew = [:] // and numbers its series from 1 again
            // No page on a Wi-Fi network, nor what the card said of the carrier on the hotspot.
            if wifi == nil { page.start(hosts: hosts, port: ConfigPage.port) } else { carrierNoAddress = nil }
            startProblem = nil
            showProblem()
            log("WireGuard on \(hosts.joined(separator: " and ")) port \(WireGuardSetup.port), \(wireGuardPeers.count) devices")
            decided(use)
            tell(.started)
        } catch {
            forgetCellular()
            // The error goes to the log, see `showProblem`: on screen it says what to do.
            startProblem = Self.problem(starting: error)
            showProblem(because: error)
            tell(.serverFailed)
        }
    }

    /// Why WireGuard can't start, for `wireGuardProblem`. Another socket on 51820 is the one reason a
    /// person can do something about: a WireGuard tunnel on this iPhone with ListenPort 51820, say.
    static func problem(starting error: Error) -> WireGuardProblem {
        "\(error)".contains("address already in use") ? .portTaken : .couldNotStart
    }

    /// Why the saved setup can't be used, for `wireGuardProblem`.
    static func problem(with error: Error) -> WireGuardProblem {
        switch error {
        case is WireGuardDevices.Unreadable: .keysUnreadable
        case is WireGuardDevices.Unsaved: .keysUnsaved
        default: .keysLocked
        }
    }

    /// The setup's problem comes first: until it's solved, the server can't start anyway. Each reason
    /// is logged once, not on every try. By the error, not the text on screen, which is the same for
    /// different reasons.
    private func showProblem(because error: Error? = nil) {
        let problem = setupProblem ?? startProblem
        if problem == nil {
            loggedProblem = nil
        } else if let error, "\(error)" != loggedProblem {
            loggedProblem = "\(error)"
            log("WireGuard not started: \(error)")
        }
        if problem != wireGuardProblem { wireGuardProblem = problem }
        if !sharing { forgetNeighbors() } // also when sharing stops, which comes through here
    }

    /// Opening Tether, and Start on a widget, in Control Center or in Shortcuts: the 10 minutes' wait
    /// for the hotspot starts again, sharing stopped while idle starts again, and sharing starts now if
    /// the hotspot is on. True when the silent sound plays, so iOS keeps Tether running after the
    /// action ends. `byYou` is a Start, which also takes away the note about a Stop from there, since
    /// whoever stopped it started it again. Opening Tether, and a stop Tether made, keep their note.
    @discardableResult
    func wake(byYou: Bool) -> Bool {
        if waitingSince != nil { waitingSince = now() }
        if idleStopped != nil { idleStopped = nil }
        if byYou, lastStop?.reason == .byYou { dismissLastStop() }
        syncWithHotspot()
        return keepAlive.sounding
    }

    /// Opening Tether starts the wait again, so there's time to turn on Personal Hotspot in Settings.
    func cameOnScreen() {
        sceneActive = true
        inBackground = false
        log("Tether on screen") // so a shared log shows whether a recovery waited for this (#231)
        // The background's last read, not the list from before the app left, until the sampler reads.
        if wireGuardConnected != watchedConnected { wireGuardConnected = watchedConnected }
        wake(byYou: false)
    }

    /// iOS moved Tether to the background, see `inBackground`.
    func enteredBackground() {
        inBackground = true
        tell(.round) // now: iOS may suspend Tether before the next round
    }

    /// Tether is coming back, before it's active again.
    func enteringForeground() {
        inBackground = false
        tell(.round)
    }

    func leftScreen() {
        sceneActive = false
        log("Tether left the screen")
        addWindow.leftScreen(now: now())
        sampler.reset() // or the first speed back on screen averages the whole time away
        speedHistory.reset()
        deviceSpeed.reset()
        forgetNeighbors()
        server.stopProbes() // nobody sees them now
        carrierAsked = false // measured again on the next visit
        watchedConnected = wireGuardConnected // not a list from an earlier time away, until the next round reads
    }

    /// The Add a device sheet came on screen. Its code works from now on, see `addWindowOpen`. With
    /// `replacing`, it gives that device a new config (M1): the device that claims the code takes its
    /// place, with its id, name, limit and pause, so its data count stays.
    func openAddWindow(replacing: WireGuardSetup.Peer.ID? = nil) {
        checkWiFi() // an approval that ends now mustn't take `replacing` with it
        expireGuests()
        // A guest whose time is up isn't there to give a new config.
        if let replacing, !currentPeers.contains(where: { $0.id == replacing }) { return }
        self.replacing = replacing
        openedFor = replacing
        // A download from just before is another device's config (#370): the page mustn't hand it out as a
        // repeat for this one. Downloads after this one are still repeated, see ConfigPageHandler.
        pageHandler.forget()
        // A code still let in from a sheet closed less than 10 minutes ago may be on another device
        // already, which would take this one's place: a new code for this one.
        // Even when the new code can't be saved: the earlier one leaves the server all the same.
        if replacing != nil, readyLetIn {
            devices.replaceReady()
            wireGuardPeersChanged()
        }
        addWindow.sheetOpened()
        followAddWindow()
    }

    /// The Add a device sheet went away. Its code works 10 more minutes, see `addWindowOpen`. Not a
    /// code for a new config: one scanned and claimed after the sheet closed would be a second device
    /// next to the one it was for, with no limit or pause. Closing leaves that device as it was.
    /// Leaving the screen doesn't come through here, so the code still works then.
    func closeAddWindow() {
        // For a guest, closing ends the code: its 10 more minutes would add a device that stays (#525).
        if isGuest(openedFor) { return endGuestCode() }
        if replacing != nil, devices.loaded {
            replacing = nil
            devices.replaceReady()
            wireGuardPeersChanged()
        }
        replacing = nil
        addWindow.sheetClosed(now: now(), sceneActive: sceneActive)
        followAddWindow()
    }

    /// When the code behind Add a device works, see `AddWindow`.
    var addWindowOpen: Bool { addWindow.isOpen(now: now(), sceneActive: sceneActive) }

    /// Puts the ready device on the server when the add window opens and takes it off when it closes.
    /// A window that opens from closed gets a new code first, so a code from an earlier window never
    /// works again, after a relaunch too, where the window starts closed. If the new code can't be
    /// saved there's none until the watcher saves one, never the old one. Checked on every watcher
    /// round, sample and page request, and when the sheet comes or goes.
    private func followAddWindow() {
        checkWiFi()
        expireGuests() // before anything lets a device in: every claim path comes through here
        let open = addWindowOpen
        // A setup that isn't read yet would bring back the saved code, so the new one waits for it.
        guard open != readyLetIn, !open || devices.loaded else { return }
        // A device whose first handshake came since the last read is listed before its code goes, but
        // only one from before the window ended: the next read can be 20 s later in the background (#161).
        if !open, running, server.running {
            claimReady(server.snapshot().peers, code: wireGuardReady?.publicKey, handshakeBy: addWindow.ends)
        }
        readyLetIn = open
        if open {
            log("WireGuard: Add a device opened, a new code for the next device")
            devices.replaceReady()
        } else {
            log("WireGuard: Add a device closed 10 minutes ago, its code no longer works")
        }
        wireGuardPeersChanged()
    }

    /// What the server lets in: the saved devices, and the ready one only while the add window is open.
    /// With Only share through a VPN on and no VPN, or the way to it not taken yet, or at the total
    /// limit, all of them paused, and the proxy too.
    private var serverSetup: WireGuardSetup {
        var setup = devices.setup
        // A guest whose time is up is let in nowhere, removed and saved or not, nor a new config of it.
        setup.peers.removeAll(where: isExpired)
        let replacedIsGone = replacing.map { id in !setup.peers.contains { $0.id == id } } ?? false
        if !readyLetIn || replacedIsGone { setup.ready = nil }
        setup.holdSchedules(at: now(), calendar: calendar)
        if onWiFi { setup.proxy = nil } // WireGuard is the only way in there
        // A paused device's new config is paused before it's claimed too. The claim copies the pause
        // into the saved setup, see `WireGuardSetup.claimReady`.
        if let replacing, setup.ready?.paused == nil, let pause = setup.pause(of: replacing) { setup.ready?.paused = pause }
        // The ready one stays, paused like the rest: left out, a device scanning the code now would
        // look like one whose config no longer works.
        return keptOut || waitsForRoute ? Self.pausingAll(setup) : setup
    }

    /// Nothing gets through for anyone, for want of a VPN or at the total limit. `Notifier` tells
    /// nobody as gone or back for it.
    var keptOut: Bool { blockedWithoutVPN || totalBlocked }

    /// The setup with every device, the ready one and the proxy paused.
    private static func pausingAll(_ setup: WireGuardSetup) -> WireGuardSetup {
        var setup = setup
        if setup.ready?.paused == nil { setup.ready?.paused = .byYou }
        for i in setup.peers.indices where setup.peers[i].paused == nil { setup.peers[i].paused = .byYou }
        if setup.proxy?.paused == nil { setup.proxy?.paused = .byYou }
        return setup
    }

    private func checkInternetRoute() {
        let over = if case let .wifi(network) = mode { internetLeaves(network.address) } else { false }
        guard over != routeOverWiFi else { return }
        log(over ? "this iPhone's internet goes out over the Wi-Fi network, not cellular" : "this iPhone's internet no longer goes out over a shared Wi-Fi network")
        routeOverWiFi = over
    }

    /// Reads whether the internet goes out through a VPN, and with Only share through a VPN on, lets
    /// the devices through or not by it. Each watcher round, and when iOS says the network changed.
    func checkVPN() {
        defer { checkCellular() } // after the devices are paused or let through by what's read here
        checkWiFi()
        checkInternetRoute()
        vpnRead = true
        let reading = internetVPN()
        let vpn = reading.vpn
        if vpn != vpnInterface {
            log(vpn.map { "the internet goes out through a VPN (\($0))" } ?? "the internet goes out without a VPN")
            vpnInterface = vpn
        }
        if reading.onlyFamily != vpnOnlyFamily {
            if let family = reading.onlyFamily { log("a VPN carries only \(family.rawValue), so it isn't one here") }
            vpnOnlyFamily = reading.onlyFamily
        }
        if reading.noIPv6Route != vpnNoIPv6Route {
            switch reading.noIPv6Route {
            case .waiting: log("IPv6 has no route while a VPN carries IPv4: the VPN counts once that has held for 10 s")
            case .counted: log("IPv6 still has no route, so the VPN for IPv4 counts")
            case nil: break
            }
            vpnNoIPv6Route = reading.noIPv6Route
        }
        let on = onlyThroughVPN()
        let turnedOn = on && onlyThroughVPNWas == false
        onlyThroughVPNWas = on
        let blocked = on && vpn == nil
        guard blocked != blockedWithoutVPN else {
            if turnedOn, !blocked, server.running { endConnectionsFromBeforeTheVPN() }
            return
        }
        blockedWithoutVPN = blocked
        if blocked { carrierHidden() }
        log(blocked ? "no VPN, so no device gets through until one is on" : "a VPN is on, devices get through again")
        if server.running { wireGuardPeersChanged() }
    }

    /// The switch was turned on with a VPN already on. What the devices and the proxy have open may
    /// have opened before the VPN came up, and iOS keeps a connection where it opened, so it would go
    /// on outside the VPN. Pausing everything for a moment ends it, as a VPN that goes does.
    private func endConnectionsFromBeforeTheVPN() {
        log("only through a VPN: ending what was open before, so it opens again through the VPN")
        do {
            try server.setPeers(Self.pausingAll(setupToSend()), dns: serverDNS, blockLocal: applyBlockLocal())
        } catch {
            log("WireGuard devices: \(error)")
        }
        wireGuardPeersChanged()
    }

    // MARK: Guests (#525)

    /// A guest whose time is up: found so before, or by the clock now.
    private func isExpired(_ peer: WireGuardSetup.Peer) -> Bool {
        timeUp.contains(peer.id) || peer.expires.map { $0 <= now() } ?? false
    }

    /// The saved devices but the guests whose time is up, their removal saved or not yet: the ones
    /// shown, let in, counted and told of.
    private var currentPeers: [WireGuardSetup.Peer] { devices.setup.peers.filter { !isExpired($0) } }

    /// A listed device with a guest time.
    private func isGuest(_ id: WireGuardSetup.Peer.ID?) -> Bool {
        devices.setup.peers.contains { $0.id == id && $0.expires != nil }
    }

    /// `serverSetup` to give the server, which drops what it counted for a guest left out of it: what
    /// the guest used since the last read is read first.
    private func setupToSend() -> WireGuardSetup {
        let setup = serverSetup
        if devices.setup.peers.contains(where: { isExpired($0) && !timeUp.contains($0.id) }) {
            recordUsage(server.snapshot(), setup: devices.setup)
        }
        return setup
    }

    /// A guest whose time is up can't be changed while its removal waits to be saved.
    private func isGone(_ id: WireGuardSetup.Peer.ID) -> Bool {
        devices.setup.peers.contains { $0.id == id && isExpired($0) }
    }

    /// A guest whose time is up goes for good, its key with it, as Remove device does, and a new
    /// config being given to it ends too. Checked before anything lets a device in, and with the
    /// limits, so at the first round at or after its time. Until the removal is saved it's left off
    /// the server and every list all the same, and each check tries again.
    private func expireGuests() {
        guard devices.loaded else { return }
        devices.saveDismissal()
        let due = devices.setup.peers.filter(isExpired)
        guard !due.isEmpty else { return }
        let new = due.filter { !timeUp.contains($0.id) }
        if !new.isEmpty {
            // What they used since the last read, while their addresses still say it's theirs.
            recordUsage(server.snapshot(), setup: devices.setup)
            // Also with a new config that no read has listed yet.
            if let guest = new.first(where: { $0.id == replacing }), let ready = devices.setup.ready, let used = readyUsage.removeValue(forKey: ready.id) {
                usageHistory.add(used, to: guest.id, name: guest.name, at: now(), in: calendar.timeZone)
            }
            timeUp.formUnion(new.map(\.id))
            // Only here, so a dismissed one doesn't come back with a retry of the removal.
            devices.noteGuests(WireGuardSetup.GuestNote(name: new.count == 1 ? new[0].name : nil, count: new.count,
                                                        at: new.compactMap(\.expires).max() ?? now()))
            tunnelsUp.subtract(new.map(\.address))
            pageHandler.forget() // a config mustn't be handed out again
            log("WireGuard: a guest's time is up, removing it")
        }
        // Add a device opened for its new config ends with it, claimed or not: by now its code is
        // another one, which would be a device that stays.
        let replaced = openedFor.map(timeUp.contains) ?? false
        if replaced { endAddWindow() }
        var next = devices.setup
        next.removeGuests(Set(due.map(\.id)))
        let saved = devices.update(next)
        if !saved, !new.isEmpty { log("WireGuard: the guest's removal couldn't be saved, it's left out and tried again") }
        guard saved || !new.isEmpty || replaced else { return }
        wireGuardPeersChanged()
        publishConnected()
        guard replaced else { return }
        // A new code only now the server has let go of the addresses.
        devices.replaceReady()
        wireGuardPeersChanged()
    }

    /// "Got it" on the note `guestNote` shows.
    func dismissGuestNote() {
        guard guestNote != nil else { return }
        if !devices.dismissGuestNote() { log("WireGuard: the dismissed guest note couldn't be saved") }
        guestNote = devices.setup.guestNote
    }

    /// VoiceOver hears of the guests' end once, and only where Home can show its note: on screen, with
    /// nothing over it. See `MainView`.
    func announceGuestNote() {
        guard sceneActive, homeInFront, let guestNote, guestNote != heardGuestNote else { return }
        heardGuestNote = guestNote
        announce(HomeNote.guestEnded(guestNote).text(now: now(), calendar: calendar))
    }

    /// Ends Add a device's code at once, its 10 minutes after the sheet closes too, where a code
    /// could let in a device that stays. The sheet, if up, shows no code by then.
    private func endAddWindow() {
        replacing = nil
        openedFor = nil
        codeGiven = nil
        readyLetIn = false
        pageHandler.forget()
        addWindow = AddWindow()
    }

    /// `endAddWindow`, its code replaced and off the server.
    private func endGuestCode() {
        endAddWindow()
        wireGuardPeersChanged()
        devices.replaceReady()
        wireGuardPeersChanged()
    }

    /// After a claim. A guest's new config is claimed once: with the code left on, the next download
    /// would be a device that stays (#525). True when that ended the code.
    @discardableResult
    private func finishClaim() -> Bool {
        let guest = isGuest(replacing)
        if let id = replacing { monthlyUsage.newCounters(id) }
        replacing = nil
        if guest { endGuestCode() } else { wireGuardPeersChanged() }
        return guest
    }

    /// Keep this device: removed for good at the end of `length`, or never with Always, judged at
    /// this moment, so one whose time is up can't be kept any more. False when nothing changed, and
    /// `guestProblem` says so when it couldn't be saved.
    @discardableResult
    func keepWireGuardDevice(_ id: WireGuardSetup.Peer.ID, for length: WireGuardSetup.KeepLength) -> Bool {
        expireGuests()
        guard let peer = currentPeers.first(where: { $0.id == id }) else { return false }
        let expires = length.expires(from: now(), calendar: calendar)
        guard devices.keep(id, until: expires) else {
            log("WireGuard: the guest time couldn't be saved, nothing changed")
            let text = peer.expires.map {
                String(localized: "The guest time couldn't be saved. It's still a guest until \(Format.until($0, now: now(), calendar: calendar)).", bundle: Copy.bundle)
            } ?? String(localized: "The guest time couldn't be saved. It stays until you remove it.", bundle: Copy.bundle)
            guestProblem = DeviceProblem(device: id, text: text)
            // Each attempt, also when the words are the ones already there.
            announce(text)
            return false
        }
        if guestProblem?.device == id { guestProblem = nil }
        // The code of a sheet open or just closed would give the guest a second config that stays.
        if expires != nil, readyLetIn || addWindowOpen { endGuestCode() }
        wireGuardPeersChanged()
        return true
    }

    /// For the Shortcuts actions. Off screen the sampler doesn't run, so the connected devices are read now,
    /// and the limits are followed first, here and below: the count can have reset since the last round.
    func shortcutState() -> ShortcutReply.State {
        checkLimits()
        var connected = wireGuardConnected
        var proxyStats = proxyStats
        if running, server.running {
            let snapshot = server.snapshot()
            connected = unpaused(snapshot.connected)
            proxyStats = snapshot.proxy
        }
        return ShortcutReply.State(running: running, connected: connected.count, problem: wireGuardProblem, proxyInUse: proxyInUse(proxyStats),
                                   idleStopped: idleStopped != nil, stoppedByYou: idleStopped?.byYou == true,
                                   lowBattery: idleStopped?.lowBattery != nil, unplugged: idleStopped?.lowBattery == .unplugged,
                                   keptAlive: !running || keepAlive.sounding, blockedWithoutVPN: blockedWithoutVPN,
                                   totalBlockedUntil: totalBlockedUntil)
    }

    /// While the total limit blocks, the day the count starts over, like "December 1".
    var totalBlockedUntil: String? { totalBlocked ? LimitAlert.day(totalPeriod.end, calendar: calendar) : nil }

    /// After `stop`, which may do nothing, see `Model.stopNow`: where Tether stands, for Stop Tether's
    /// answer.
    func shortcutStop(_ stop: () -> Void) -> ShortcutReply.State {
        let wifi = wifiApproval != nil
        stop()
        var state = shortcutState()
        state.wifiStopped = wifi && wifiApproval == nil
        return state
    }

    /// Every saved device for List Tether Devices (#310), connected by the server's latest read,
    /// so a launch in the background for the action says it right too, and none while not sharing.
    /// Nil while the saved setup can't be read, before the first unlock after a restart, say.
    func shortcutDevices() -> [ShortcutReply.Device]? {
        guard devices.loaded else { return nil }
        checkLimits()
        let connected = running && server.running ? unpaused(server.snapshot().connected) : []
        return currentPeers.map {
            let status = DeviceStatus($0, connected: connected, keptOut: blockedWithoutVPN, onlyFamily: vpnOnlyFamily, totalBlocked: totalBlocked)
            return ShortcutReply.Device(id: $0.id, name: $0.name,
                                        status: status.label(now: now(), calendar: calendar, standing: limitStanding(of: $0.id)))
        }
    }

    /// Pause Tether Device (#310): the pause the Pause menu makes, and what to say. A device already
    /// paused takes the new length, whatever paused it: one at its limit is paused at it again at the
    /// end, see `checkLimits`. `name` is the shortcut's, for a device removed since it was picked.
    func shortcutPause(_ id: WireGuardSetup.Peer.ID, named name: String, for length: WireGuardSetup.PauseLength) -> String {
        guard devices.loaded else { return ShortcutReply.unreadable }
        guard let peer = currentPeers.first(where: { $0.id == id }) else { return ShortcutReply.gone(name) }
        let pause = length.pause(from: now(), calendar: calendar)
        guard self.pause(id, pause, problem: String(localized: "The device couldn't be paused.", bundle: Copy.bundle)) else { return ShortcutReply.notSaved }
        let until = pause.until.map { Format.until($0, now: now(), calendar: calendar) }
        return ShortcutReply.paused(peer.name, until: until, wasPaused: peer.paused != nil)
    }

    /// Resume Tether Device (#310): what Resume on its screen does, and what to say.
    func shortcutResume(_ id: WireGuardSetup.Peer.ID, named name: String) -> String {
        guard devices.loaded else { return ShortcutReply.unreadable }
        checkLimits()
        guard let peer = currentPeers.first(where: { $0.id == id }) else { return ShortcutReply.gone(name) }
        guard peer.paused != nil else { return ShortcutReply.notPaused(peer.name, totalBlockedUntil: totalBlockedUntil) }
        resumeWireGuardDevice(id)
        return devices.setup.pause(of: id) == nil ? ShortcutReply.resumed(peer.name, totalBlockedUntil: totalBlockedUntil) : ShortcutReply.notSaved
    }

    /// On screen, or the sound sounds while the hotspot is on: without it iOS suspends Tether soon,
    /// so it isn't sharing for long (#164), and the widgets mustn't say it is.
    var staysRunning: Bool { !running || heldAwake }

    /// For the Live Activity: not stopped, whether or not the sound sounds this moment (a call takes
    /// it for a while), so it lasts from a start to a stop and through a wait for the hotspot.
    var up: Bool { idleStopped == nil && (running || heldAwake) }

    /// For the widgets: sharing, or waiting for the hotspot, and staying so: on screen, or with the
    /// sound keeping Tether running.
    var awake: Bool { idleStopped == nil && heldAwake }

    /// What keeps iOS from suspending Tether in what it does now, the rule the three above share: on
    /// screen, or the sound, sounding while the hotspot is on, or at least playing while Tether waits
    /// for it (a call can take the sound for a while then).
    private var heldAwake: Bool { sceneActive || (running ? keepAlive.sounding : keepAlive.playing) }

    /// A connection is open on the proxy and it lets it through: what Home, the widgets and
    /// Shortcuts count as using Tether. On a Wi-Fi network there's no proxy.
    var proxyInUse: Bool { proxyInUse(proxyStats) }

    private func proxyInUse(_ stats: ProxyStats) -> Bool {
        guard !onWiFi, let proxy, proxy.on else { return false }
        return ProxyStatus(proxy, stats: stats, hotspotOn: running, keptOut: blockedWithoutVPN, onlyFamily: vpnOnlyFamily, totalBlocked: totalBlocked).inUse
    }

    /// Who uses Tether, by the latest read on screen, for Home.
    var usingTether: UsingTether {
        UsingTether(devices: wireGuardConnected.count, proxy: proxyInUse,
                    paused: wireGuardPeers.filter { $0.paused != nil }.count,
                    added: !wireGuardPeers.isEmpty || !onWiFi && proxy?.on == true, wiFi: onWiFi)
    }

    /// The connected devices for the widgets, in the list's order, by the latest read.
    var connectedPeers: [WireGuardSetup.Peer] {
        let connected = connectedNow
        return wireGuardPeers.filter { connected.contains($0.address) }
    }

    /// Stop on a widget, in Control Center or in Shortcuts: stops sharing now, as the idle stop does, and stays
    /// stopped with the hotspot on until Tether is opened or started again (`wake`). The sound stops,
    /// so iOS suspends Tether. Says whether it was sharing. Not while Tether is on screen, where
    /// nothing stops it but the hotspot, like the idle stop: opening it is what starts it again.
    /// Except on a Wi-Fi network, which has no hotspot to turn off: there, on screen, it's Stop in
    /// Tether, see `stopWiFi`.
    @discardableResult
    func stopNow() -> Bool {
        if sceneActive, !stopsOnScreen { ignoreStop() }
        guard !sceneActive || stopsOnScreen, idleStopped == nil else { return false }
        let was = running
        if sceneActive {
            log("Stop on a widget, in Control Center or in Shortcuts, with Tether on screen")
            stopWiFi() // nothing stays stopped: the hotspot still starts by itself
            return was
        }
        log("stopped by you (widget, Control Center or Shortcuts), until Tether is opened or started")
        stop(IdleStopped(at: now(), after: idleStopAfter(), byYou: true))
        return was
    }

    /// Stop pressed while Tether is open does nothing, and says so on Home until "Got it" (M11).
    /// `Model` calls this for a Stop that came while Tether was on screen behind Control Center.
    func ignoreStop() {
        log("Stop pressed while Tether is open, nothing stopped")
        if !stopIgnored { stopIgnored = true }
    }

    /// "Got it" on the note `stopIgnored` shows.
    func dismissStopIgnored() {
        if stopIgnored { stopIgnored = false }
    }

    /// "Got it" on the note `lastStop` shows. It stays gone after a relaunch.
    func dismissLastStop() {
        guard lastStop != nil else { return }
        lastStop = nil
        noteDefaults.map(LastStop.clear)
    }

    /// Stops sharing and the sound, and stays stopped with the hotspot on until `wake`.
    private func stop(_ stopped: IdleStopped) {
        idleStopped = stopped
        // Saved now: iOS suspends Tether once the sound stops, and may end it before anyone looks.
        // Only a stop of sharing: a Stop with the hotspot off, or WireGuard not running, stopped
        // nothing anyone used.
        if sharing {
            let last = LastStop(stopped)
            lastStop = last
            noteDefaults.map(last.save)
        }
        if stopIgnored { stopIgnored = false } // this Stop did something
        let wasWiFi = wifiApproval != nil
        wifiApproval = nil // a stop ends the approval: opening Tether doesn't bring it back
        wifiEnded = nil
        if running { stopSharing() }
        if wasWiFi { forgetAddWindow() }
        // Nobody is connected to a stopped server, and no later round may get to say so: iOS suspends
        // Tether once the sound stops, and the widgets are told right after this.
        watchedConnected = []
        if !wireGuardConnected.isEmpty { wireGuardConnected = [] }
        waitingSince = .distantPast // so the next rounds don't start the sound again, see keepAliveWhileSharing
        keepAlive.stop()
        let reason: StatsSession.EndReason = switch stopped.lowBattery {
        case .unplugged: .unplugged
        case .some: .lowBattery
        case nil: stopped.byYou ? .byYou : .idle
        }
        tell(.stopped(reason))
    }

    /// Gives up on saved keys this version can't read: a new server key and no devices.
    func resetWireGuard() {
        pageHandler.forget()
        devices.reset()
        publishSetup()
        showSetupProblem()
        guard devices.loaded else { return }
        log("WireGuard keys started over")
        if running, let boundHost { startWireGuard(on: boundHost) }
    }

    /// The setup a backup is made of (#372). Nil until the saved one is read: before that it's a
    /// placeholder whose keys no device uses. Guests whose time is up count as removed, whether or not
    /// that's saved yet and whatever the clock says since (#525).
    var backupSetup: WireGuardSetup? {
        guard devices.loaded else { return nil }
        var setup = devices.setup
        setup.removeGuests(Set(setup.peers.filter(isExpired).map(\.id)))
        return setup
    }

    enum RestoreResult: Equatable {
        case restored
        /// What the restore cuts off isn't what the warning showed any more: nothing was restored.
        case devicesChanged([TetherBackup.CutOff])
        /// The setup can't be read, the restore couldn't be saved, or a device that connected with the
        /// code couldn't be: nothing changed.
        case notSaved
    }

    /// What restoring `backup` would give now, see `TetherBackup.restoring`, nil for a file that
    /// can't be restored. Nothing is cut off while the setup can't be read.
    func restoring(_ backup: TetherBackup) -> (setup: WireGuardSetup, cutOff: [TetherBackup.CutOff])? {
        try? backup.restoring(over: backupSetup, at: now())
    }

    /// What a restore of `backup` cuts off and leaves out here.
    func cutOff(by backup: TetherBackup) -> [TetherBackup.CutOff] {
        restoring(backup)?.cutOff ?? []
    }

    /// Restores `backup`, see `restoreWireGuard`, only while what it cuts off is still `shown`, the
    /// list the warning showed (#388). A code can still be claimed up to 10 minutes after Add a device
    /// closes, so the server reads the handshakes again first: a device that connected with it a
    /// moment ago is listed too, though the server's own read of its handshake is a second away. One
    /// whose claim can't be saved isn't listed, and the restore would cut it off unnamed, so nothing is
    /// restored. A device that scanned the code and hasn't connected yet can't be seen: the warning
    /// says so.
    func restore(_ backup: TetherBackup, cutOff shown: [TetherBackup.CutOff]) -> RestoreResult {
        // Read before the window is followed, so a claim at a window that has just ended sees it too.
        let code = wireGuardReady?.publicKey
        let peers = server.running ? server.freshSnapshot().peers : nil
        followAddWindow()
        if let peers { claimReady(peers, code: code) }
        if readyLetIn, let ready = wireGuardReady, ready.publicKey == code, peers?[ready.address]?.connected == true {
            log("WireGuard: a device that connected with the QR code couldn't be listed, nothing restored")
            return .notSaved
        }
        guard backupSetup != nil, let restored = restoring(backup) else { return .notSaved }
        guard restored.cutOff == shown else {
            log("WireGuard: the devices changed since the restore's warning, nothing restored")
            return .devicesChanged(restored.cutOff)
        }
        return restoreWireGuard(restored.setup, settings: backup.settings, keepTotalLimit: backup.totalLimit == nil) ? .restored : .notSaved
    }

    /// Replaces the WireGuard setup with a backup's (#372), and the settings with `settings`, all at
    /// once on the main actor, so no read in between writes hosts into the restored devices by
    /// address. Saved first, with what's left to do outside the Keychain (#388): when it can't be,
    /// nothing changes and a running server goes on. Then what the old run used is counted, the server
    /// stops once, drops the bytes it carried for each address (a restored device at an address another
    /// device used would start with those, and could pause at its limit), the restore is finished (see
    /// `finishRestore`), and the server starts once with the backup's key. The devices in the backup
    /// connect again by themselves. The ready device is new, and isn't let in until Add a device opens.
    /// The proxy keeps this iPhone's id, so its count here goes on. A device kept by its key keeps
    /// where its config points as known here, newer than the backup's. Only over a setup that was read:
    /// with a locked Keychain the setup is a placeholder, and one this version can't decode a newer
    /// Tether may read. With `keepTotalLimit`, for a backup that says nothing of the total limit,
    /// this iPhone's stays. What it counted for the total always stays. False when nothing was restored.
    @discardableResult
    func restoreWireGuard(_ restored: WireGuardSetup, settings: TetherBackup.Settings? = nil, keepTotalLimit: Bool = false) -> Bool {
        guard devices.loaded else { return false }
        var next = restored
        if keepTotalLimit { next.totalLimit = devices.setup.totalLimit }
        // The guests removed here are never forgotten, whatever the backup is.
        next.expiredGuests = devices.setup.expiredGuests
        next.remember(restored.expiredGuests ?? [])
        // Nor does a backup have the note about the ones removed here.
        next.guestNote = devices.setup.guestNote
        // The server's proxy counter has no id: under a new one it would all count again. A backup
        // without a proxy leaves this one, off.
        if devices.loaded, var here = devices.setup.proxy {
            if let backup = next.proxy { here = WireGuardSetup.Proxy(id: here.id, on: backup.on, paused: backup.paused, limit: backup.limit, schedule: backup.schedule) } else { here.on = false }
            next.proxy = here
        }
        for i in next.peers.indices {
            guard let here = devices.setup.peers.first(where: { $0.publicKey == next.peers[i].publicKey }), let host = here.host else { continue }
            if let hotspot = here.onHotspot { next.peers[i].point(at: hotspot) }
            next.peers[i].point(at: host, overWiFi: here.hotspotHost != nil) // keeps what it had for the hotspot
        }
        let before = devices.setup
        // As with setLimit: a resume or a notice for the old limit doesn't hold for a new one.
        let changedLimits = (next.peers.map(\.id) + [next.proxy?.id].compactMap { $0 }).filter { next.limit(of: $0) != before.limit(of: $0) }
        let pending = WireGuardSetup.PendingRestore(restoredAt: now(), timeZone: calendar.timeZone, settings: settings?.saved,
                                                    clearMarks: changedLimits,
                                                    clearUsage: next.peers.map(\.id).filter { id in !before.peers.contains { $0.id == id } },
                                                    clearTotalMarks: next.totalLimit != before.totalLimit)
        do {
            try devices.restore(next, pending: pending)
        } catch {
            log("WireGuard: the backup couldn't be saved, nothing changed: \(error)")
            return false
        }
        server.stop()
        // Its last counters, by the addresses before the restore, as stopSharing counts them: the
        // devices kept using data while the backup was saved, and setPeers below drops them.
        recordUsage(server.snapshot(), setup: before)
        tunnelsUp = []
        watchedConnected = []
        if !wireGuardConnected.isEmpty { wireGuardConnected = [] }
        // Stopped, the server keeps what it carried only for the addresses it's given: none.
        try? server.setPeers(WireGuardSetup(serverPrivateKey: Data(), peers: []), dns: serverDNS, blockLocal: applyBlockLocal())
        for peer in devices.setup.peers { monthlyUsage.newCounters(peer.id) }
        finishRestore(pending)
        followTotalLimit() // also with no start to come
        checkVPN() // before the start, so Only share through a VPN keeps everyone out without one
        pageHandler.forget()
        addWindow = AddWindow()
        replacing = nil
        readyLetIn = false
        publishSetup()
        showSetupProblem()
        log("WireGuard setup restored from a backup, \(devices.setup.peers.count) devices")
        if running, let boundHost { startWireGuard(on: boundHost) }
        followSchedules()
        return true
    }

    /// What a restore changes outside the Keychain (#388): the marks of each limit it changed, the
    /// settings, the reset day they may move, from when and where the restore was saved, and the usage
    /// without the devices it removed, or what's left on disk of those it brought back, saved now, not
    /// within a minute. Then, last and in the same store, the note that this restore is applied, see
    /// `checkPendingRestore`. All of it at once on the main actor, before anything else can change a
    /// setting or a mark, so running it again after a crash part way, even weeks later, gives what
    /// running it once does.
    private func finishRestore(_ pending: WireGuardSetup.PendingRestore) {
        for id in pending.clearMarks { monthlyUsage.clearMarks(id) }
        if pending.clearTotalMarks { monthlyUsage.clearTotalMarks() }
        if let settingsDefaults { pending.settings?.apply(to: settingsDefaults) }
        var restoredIn = calendar
        if let timeZone = pending.timeZone { restoredIn.timeZone = timeZone }
        followResetDay(at: pending.restoredAt, calendar: restoredIn)
        keepUsageOfSetup(dropping: pending.clearUsage)
        usageUnsaved = true
        saveUsage()
        guard let settingsDefaults else {
            devices.clearPendingRestore() // nowhere to note it: nothing saved waits on it either
            return
        }
        settingsDefaults.set(pending.id.uuidString, forKey: WireGuardSetup.PendingRestore.appliedKey)
        restoreNotedAt = now()
    }

    /// The setup and the settings are saved apart, the setup in the Keychain and the settings in
    /// UserDefaults, and Tether can stop between the two (#388). So the restore is saved with the
    /// setup, see `WireGuardSetup.PendingRestore`, and finished from there. This runs once the setup
    /// is read, at launch or once the Keychain unlocks, before any start, so restored devices never
    /// run with the old settings: Only share through a VPN, local networks or DNS.
    ///
    /// Without the note that `finishRestore` writes last, with the record's id, Tether stopped before
    /// it finished, and it's finished now. With it, only the record goes: applying it again would undo
    /// a setting changed since, or a resume over a new limit. The record goes a minute after the note
    /// is written, or after a launch reads it, see `clearFinishedRestore`, not right after: UserDefaults
    /// reaches the disk a moment after a value is set, a launch can read it back before then, and a
    /// restart in that moment, with the record gone, would leave the restored setup with the old
    /// settings and nothing to finish them. A record that can't be cleared is tried again a minute
    /// later, and after the next launch.
    private func checkPendingRestore() {
        guard devices.loaded, let pending = devices.setup.pendingRestore else { return }
        if settingsDefaults?.string(forKey: WireGuardSetup.PendingRestore.appliedKey) == pending.id.uuidString {
            restoreNotedAt = now()
            return
        }
        log("WireGuard: finishing a restore that was cut off")
        finishRestore(pending)
        // Off screen with the switch off, the round that reads the setup skips checkVPN, so a block
        // read under the old settings would hold through its start.
        if vpnRead { checkVPN() }
    }

    /// The record of a restore noted applied goes on a watcher round a minute later, by when the note
    /// is on disk (#388), not left for a later launch: one that reads no note, its defaults gone with
    /// the app deleted and installed again while the Keychain stays, would apply the backup's settings
    /// over every change since.
    private func clearFinishedRestore() {
        guard let noted = restoreNotedAt, now().timeIntervalSince(noted) >= 60 else { return }
        guard let pending = devices.setup.pendingRestore,
              settingsDefaults?.string(forKey: WireGuardSetup.PendingRestore.appliedKey) == pending.id.uuidString else {
            restoreNotedAt = nil
            return
        }
        restoreNotedAt = devices.clearPendingRestore() ? nil : now()
    }

    /// Only the name Tether shows changes. The tunnel already imported keeps its own name.
    func renameWireGuardDevice(_ id: WireGuardSetup.Peer.ID, to name: String) {
        if isGone(id) { return }
        let renamed = devices.rename(id, to: name)
        if !renamed { log("WireGuard: the new name couldn't be saved") }
        showDeviceProblem(renamed ? nil : DeviceProblem(device: id, text: String(localized: "The new name couldn't be saved.", bundle: Copy.bundle)))
        publishSetup()
    }

    /// False when the removal couldn't be saved, and the device stays.
    @discardableResult
    func removeWireGuardDevice(_ id: WireGuardSetup.Peer.ID) -> Bool {
        let removed = devices.remove(id)
        if removed { pageHandler.forget() } // its config mustn't be handed out again
        if !removed { log("WireGuard: the removal couldn't be saved, the device stays") }
        showDeviceProblem(removed ? nil : DeviceProblem(device: id, text: String(localized: "The device couldn't be removed.", bundle: Copy.bundle)))
        wireGuardPeersChanged()
        return removed
    }

    /// Paused, a device stays on the server, so its tunnel stays up, but nothing gets through until
    /// it's resumed. A pause that couldn't be saved changes nothing, and its screen says so.
    /// A device already paused stays paused for its reason: one paused at its limit just now, before
    /// the screen showed it, still connects again when the count resets.
    /// The proxy is paused the same way, by its id. For a set time (#312), from this session's clock,
    /// and the first round at or after its end resumes it, see `checkLimits`.
    func pauseWireGuardDevice(_ id: WireGuardSetup.Peer.ID, for length: WireGuardSetup.PauseLength = .untilResumed) {
        guard devices.setup.pause(of: id) == nil else { return }
        pause(id, length.pause(from: now(), calendar: calendar), problem: String(localized: "The device couldn't be paused.", bundle: Copy.bundle))
    }

    /// A device paused at its limit, resumed by hand while it's still at it, goes over it until the
    /// count resets, see `checkLimits`. One the count already let go (the reset, before a read caught
    /// up) doesn't.
    func resumeWireGuardDevice(_ id: WireGuardSetup.Peer.ID) {
        let atLimit = devices.setup.pause(of: id) == .atLimit && devices.setup.limit(of: id).map { usage(of: id).thisMonth.total >= $0 } == true
        guard pause(id, nil, problem: String(localized: "The device couldn't be resumed.", bundle: Copy.bundle)), atLimit else { return }
        monthlyUsage.markResumedOver(id, at: now(), calendar: calendar)
        usageUnsaved = true
    }

    /// Its data limit per month, or nil for none. It counts at once: lowered below what the device used
    /// this month, the device is paused, raised above it or removed, a device paused at it resumes. A
    /// resume or a notice for the old limit doesn't hold for the new one. False when it couldn't be
    /// saved, and the device's screen says so. The proxy's too, by its id.
    @discardableResult
    func setLimit(_ id: WireGuardSetup.Peer.ID, _ limit: UInt64?) -> Bool {
        if isGone(id) { return false }
        // The same limit picked again changes nothing, so a resume over it still holds.
        if devices.setup.limit(of: id) == limit { return true }
        guard devices.limit(id, limit) else {
            log("WireGuard: the new limit couldn't be saved")
            showDeviceProblem(DeviceProblem(device: id, text: String(localized: "The new limit couldn't be saved.", bundle: Copy.bundle)))
            publishSetup()
            return false
        }
        showDeviceProblem(nil)
        monthlyUsage.clearMarks(id)
        usageUnsaved = true
        publishSetup()
        checkLimits()
        return true
    }

    /// When the device or the proxy pauses itself (#347), or nil for never. It counts at once: what
    /// the old one paused is lifted and a window of the new one that holds is followed, in one save.
    /// False when it couldn't be saved, and its screen says so.
    @discardableResult
    func setSchedule(_ id: WireGuardSetup.Peer.ID, _ schedule: WireGuardSetup.Schedule?) -> Bool {
        if isGone(id) { return false }
        let saved = checkLimits { $0.setSchedule(id, schedule) }
        if !saved { log("WireGuard: the schedule couldn't be saved, nothing changed") }
        showDeviceProblem(saved ? nil : DeviceProblem(device: id, text: String(localized: "The schedule couldn't be saved.", bundle: Copy.bundle)))
        return saved
    }

    /// Turns the HTTP proxy on or off (#78). Add a device turns it on, its screen off. Go listens from
    /// the next change, which this sends, and the stats are read at once, for where it listens. False
    /// when it couldn't be saved: then nothing changes, and `proxyProblem` says so.
    @discardableResult
    func setProxy(on: Bool) -> Bool {
        if on { checkLimits() } // the count can have reset since the last look
        let current = devices.setup.proxy
        // Under the total's block, on again keeps a pause by you: a lift mustn't find it resumed.
        let resume = !totalBlocked
        // Already so: Add a device opens on it again, say. On again still resumes a pause by you.
        if (current?.on ?? false) == on, !(on && resume && current?.paused?.byPerson == true) {
            if proxyProblem != nil { proxyProblem = nil }
            return true
        }
        guard devices.proxy(on: on, at: now(), calendar: calendar, resume: resume) else {
            log("Proxy: turning it \(on ? "on" : "off") couldn't be saved")
            proxyProblem = on ? String(localized: "The proxy couldn't be turned on.", bundle: Copy.bundle) : String(localized: "The proxy couldn't be turned off.", bundle: Copy.bundle)
            return false
        }
        if proxyProblem != nil { proxyProblem = nil }
        log("Proxy: turned \(on ? "on" : "off")")
        wireGuardPeersChanged()
        followSchedules() // turned on in a window of its own
        publishProxyStats(server.snapshot().proxy)
        return true
    }

    /// The server's counters for the Diagnostics screen, read when the screen asks: published, they
    /// would redraw every view that watches the model each second (#166).
    var serverDiagnostics: ServerDiagnostics { server.snapshot().diagnostics }

    private func publishProxyStats(_ stats: ProxyStats) {
        var stats = stats
        stats.run = serverRuns
        if stats != proxyStats { proxyStats = stats }
    }

    /// Where the device's or the proxy's use this period stands against its limit, for its row (M2).
    func limitStanding(of id: WireGuardSetup.Peer.ID) -> LimitStanding {
        followResetDay()
        return LimitStanding(used: monthlyUsage.of(id, at: now(), calendar: calendar).thisMonth.total, limit: devices.setup.limit(of: id))
    }

    /// Resumed at its limit this period, so it's over it until the count resets.
    func overLimit(_ id: WireGuardSetup.Peer.ID) -> Bool {
        followResetDay()
        return monthlyUsage.resumedOver(id, at: now(), calendar: calendar)
    }

    /// When the counts and the limits start over, on the session's clock, see `MonthlyUsage.nextReset`.
    var nextReset: Date {
        followResetDay()
        return monthlyUsage.nextReset(at: now(), calendar: calendar)
    }

    /// The running count, from its start to `nextReset`, for the screens' "since Nov 15", see
    /// `Format.period`.
    var period: DateInterval {
        followResetDay()
        return monthlyUsage.period(at: now(), calendar: calendar)
    }

    /// The period the total's count is in, like `period`, but the later one after the clock was set
    /// back: its end is when the total limit lets go, and a lift ends.
    var totalPeriod: DateInterval {
        followResetDay()
        return monthlyUsage.totalPeriod(at: now(), calendar: calendar)
    }

    /// The period before `period`, for the device screen's row, see `Format.lastPeriod`.
    var lastPeriod: DateInterval {
        followResetDay()
        return monthlyUsage.lastPeriod(at: now(), calendar: calendar)
    }

    /// Settings changed the reset day: followed now, so the screens show the new dates when Settings
    /// closes, not at the next read.
    func resetDayChanged() {
        followResetDay()
        checkLimits()
        willChange()
    }

    /// A new reset day counts from now, or from `date`, see `MonthlyUsage.setResetDay`. Saved at once,
    /// so a relaunch doesn't move the change to its own time. Not before the setup is read: a reset
    /// day a restore cut off had already saved counts from the restore, which `checkPendingRestore`
    /// finishes only then (#388).
    private func followResetDay(at date: Date? = nil, calendar: Calendar? = nil) {
        guard devices.loaded else { return }
        let day = resetDay()
        guard day != monthlyUsage.resetDay else { return }
        monthlyUsage.setResetDay(day, at: date ?? now(), calendar: calendar ?? self.calendar)
        usageUnsaved = true
        saveUsage()
    }

    @discardableResult
    private func pause(_ id: WireGuardSetup.Peer.ID, _ pause: WireGuardSetup.Pause?, problem: String) -> Bool {
        if isGone(id) { return false }
        let saved = devices.pause(id, pause, at: now(), calendar: calendar)
        if !saved { log("WireGuard: the \(pause == nil ? "resume" : "pause") couldn't be saved, nothing changed") }
        showDeviceProblem(saved ? nil : DeviceProblem(device: id, text: problem))
        wireGuardPeersChanged()
        publishConnected()
        return saved
    }

    /// The devices the notifications follow, see `Notifier`. A paused one neither connects nor
    /// disconnects, so pausing one tells nothing, and doesn't ask for permission to.
    var notifiedPeers: [WireGuardSetup.Peer] { wireGuardPeers.filter { $0.paused == nil } }

    /// Who is connected, from who has a tunnel up: a paused device's tunnel can be up, but nothing gets through.
    /// A device kept out for want of a VPN still counts: it's there and gets through by itself once a
    /// VPN is on, so it stays in the list, holds the idle stop off, and Add a device can finish with it.
    private func unpaused(_ connected: Set<String>) -> Set<String> {
        if totalBlocked { return [] } // the total's block is a pause for everyone
        return connected.subtracting(devices.setup.peers.filter { $0.paused != nil || isExpired($0) }.map(\.address))
    }

    private func publishConnected() {
        let connected = unpaused(tunnelsUp)
        if connected != wireGuardConnected { wireGuardConnected = connected }
        // Off screen the idle stop reads the watcher's list, so a pause that began or ended in this
        // round counts in it now, not at the next read.
        if !sceneActive { watchedConnected = connected }
    }

    /// It names its device, so another device's screen doesn't show it.
    struct DeviceProblem: Equatable {
        let device: WireGuardSetup.Peer.ID
        let text: String
    }

    /// The last change to a device decides: one that saves clears it, one that doesn't names itself.
    private func showDeviceProblem(_ problem: DeviceProblem?) {
        if problem != wireGuardDeviceProblem { wireGuardDeviceProblem = problem }
    }

    /// Where devices reach Tether. On an IPv6 hotspot, while mDNS can answer it, the iPhone's name,
    /// for every config: the QR code, the file for a computer or router, and the page's download.
    /// The name leads to whatever IPv6 address the iPhone has, so a config made now keeps working
    /// after the next cellular session's new address, and can be made before any device joins (#65).
    /// Otherwise `addressHost`.
    var deviceHost: String? {
        if namedHost, let name { return name }
        if let wifiName { return wifiName }
        return addressHost
    }

    /// The hotspot address Tether listens on, or the usual one while it doesn't, for a QR code
    /// scanned before the hotspot is on. None on a carrier that gives the iPhone IPv6 only, until a
    /// device joins the hotspot: 172.20.10.1 can't be reached there, and the iPhone's IPv6 address on
    /// the hotspot only comes with the hotspot's first device.
    private var addressHost: String? {
        if running { return boundHost ?? Hotspot.host }
        return onIPv6OnlyCarrier ? nil : Hotspot.host
    }

    /// Devices reach the iPhone over IPv6: the carrier gives it IPv6 only, or Tether listens on its
    /// IPv6 address.
    private var ipv6Hotspot: Bool { !onWiFi && (onIPv6OnlyCarrier || (running && boundHost?.contains(":") == true)) }

    /// Configs name the iPhone: on an IPv6 hotspot, while mDNS can answer the name. Not without mDNS,
    /// before the Local Network screen (nothing is answered yet), or while the name fails (taken by
    /// another device, or refused): then a device told its name isn't answering gets the address
    /// from Give it a new config, not the same name again. Before the hotspot is on, and while it has
    /// 172.20.10.1 before its IPv6 address, the name isn't answered yet, but will be once the address
    /// comes: a config with 172.20.10.1 would never reach a Mac, an iPhone or an iPad there. Only if
    /// the hotspot had an IPv6 address before, though: one that never had one may stay on 172.20.10.1,
    /// where nothing would ever answer the name, so until then the config keeps the address.
    private var namedHost: Bool {
        guard ipv6Hotspot, let hostName, localNetworkIntroduced(), hostName.failure == nil else { return false }
        return listeningIPv6 != nil || hadIPv6()
    }

    /// Where Tether listens while the hotspot is on. On a carrier that gives the iPhone IPv6 only,
    /// its IPv6 address and 172.20.10.1 too: the hotspot gives a Windows PC IPv4 there, and only a
    /// Mac, an iPhone or an iPad takes none (#98). Elsewhere only 172.20.10.1.
    var boundHosts: [String] { boundHost.map(Self.hosts(for:)) ?? [] }

    /// 172.20.10.1 first: it never changes, and a computer with IPv4 on the hotspot reaches it.
    private static func hosts(for hotspot: String) -> [String] {
        hotspot.contains(":") ? [Hotspot.host, hotspot] : [hotspot]
    }

    /// The addresses Add a device > Computer shows for the config page, see `boundHosts`. Addresses
    /// only: nothing answers the name before the hotspot has its IPv6 address, and a computer with
    /// IPv4 there can't look it up. None with the hotspot off on a carrier that gives the iPhone IPv6
    /// only, though the file for a computer can be shared then.
    var pageHosts: [String] {
        if onWiFi { return [] }
        return running ? boundHosts : addressHost.map { [$0] } ?? []
    }

    /// The addresses of `pageHosts` whose listener is taking connections: where the PAC can be fetched.
    var pageReadyHosts: [String] { page.readyHosts }

    /// Where a device reaches Tether, by where its handshake ("ip:port", "[ip]:port") or page
    /// request ("ip") came from: 172.20.10.1 from IPv4 while Tether listens there, else
    /// `deviceHost`. A device whose last handshake isn't known goes by `deviceHost` too.
    private func host(reachedFrom client: String?) -> String? {
        if let ip = PeerStats.address(client), IPv4Address(ip) != nil, boundHosts.contains(Hotspot.host) { return Hotspot.host }
        return deviceHost
    }

    /// The address a handshake ("ip:port", "[ip]:port") reached: like `host(reachedFrom:)`, but never
    /// the name. The name leads to the same IPv6 address, so a handshake can't tell whether the
    /// device's config has the name or the address: `claimReady` and `rememberHosts` decide that.
    private func address(reachedFrom client: String?) -> String? {
        if let ip = PeerStats.address(client), IPv4Address(ip) != nil, boundHosts.contains(Hotspot.host) { return Hotspot.host }
        return addressHost
    }

    /// The IPv6 address Tether listens on, for the name. Nil without the hotspot or on IPv4.
    private var listeningIPv6: String? {
        guard running, server.running, let boundHost, boundHost.contains(":") else { return nil }
        return boundHost
    }

    /// The iPhone's name, from the server's key. Nil until the keys are read.
    private var name: String? { devices.loaded ? HostName.name(for: devices.setup.serverPublicKey) : nil }

    /// Each round: the name answers with the address devices reach Tether at, and goes with it: the
    /// Wi-Fi network's while it's shared, on that interface only, else the hotspot's IPv6 address,
    /// else 172.20.10.1, so one Endpoint does for both. Never IPv4 on a carrier that gives the iPhone
    /// IPv6 only, see `MDNSHostName`.
    private func followHostName() {
        guard let hostName, let name, localNetworkIntroduced() else { return }
        let serving = running && server.running
        if case let .wifi(network) = mode {
            hostName.publish(name, at: serving && wifiApproval != nil ? network.address : nil, on: network.index)
        } else {
            let ipv4 = serving && !onIPv6OnlyCarrier && boundHost == Hotspot.host ? Hotspot.host : nil
            hostName.publish(name, at: listeningIPv6 ?? ipv4)
        }
    }

    /// The name while mDNS has confirmed it for the Wi-Fi network being shared, so a config made there
    /// only names what can be looked up.
    private var wifiName: String? {
        guard case let .wifi(network) = mode, let name,
              hostName?.published == HostNameRecord(name: name, address: network.address, interface: network.index)
        else { return nil }
        return name
    }

    /// The device's config points at an address Tether doesn't listen on, so it can't connect until
    /// it's added again (#65). That happens only to the IPv6 address of a carrier that gives the
    /// iPhone IPv6 only, which comes with each cellular session, or goes when the carrier gives it
    /// IPv4 again. Tether always listens on 172.20.10.1, see `boundHosts`. While the hotspot
    /// is off, or for a device saved before Tether kept where it points, it's not known, and no. A
    /// device that is connected reaches Tether, whatever is saved, see `rememberHosts`. A config
    /// with the iPhone's name follows the iPhone's address, see `followHostName`. It needs a new one
    /// while mDNS can't answer the name: taken by another device, or refused. A new config from the page then has the address.
    func needsNewConfig(_ peer: WireGuardSetup.Peer) -> Bool { newConfig(peer) != nil }

    /// Why a device needs a new config, which its row and screen say, see `needsNewConfig`.
    enum NewConfig: Equatable {
        /// Its config points at an address, or a name, this iPhone doesn't have now.
        case oldAddress
        /// Its config uses this iPhone's name, which mDNS isn't answering on the hotspot.
        case nameNotAnswered
    }

    func newConfig(_ peer: WireGuardSetup.Peer) -> NewConfig? {
        guard running, let host = peer.host, !connectedNow.contains(peer.address) else { return nil }
        if HostName.isName(host) {
            guard host == name else { return .oldAddress }
            guard onWiFi || listeningIPv6 != nil || !onIPv6OnlyCarrier else { return nil } // the name comes with the IPv6 address
            return hostName.map { $0.failure == nil } == true ? nil : .nameNotAnswered
        }
        return boundHosts.contains(host) ? nil : .oldAddress
    }

    /// The config of Add a device's QR code for an iPhone or iPad and its file for a computer or
    /// router, pointing at `deviceHost`. None while there's no `deviceHost`, so no config is made that
    /// can't connect.
    ///
    /// Only for what the sheet shows: it records where the shown code points, for `claimReady`, from
    /// the sheet's body, each time it's drawn. Nothing on screen observes that record, so the body
    /// publishes no change. The page and everything else use `wireGuardConfig(for:host:)`.
    func wireGuardConfig(for ready: WireGuardSetup.Ready) -> String? {
        guard let host = deviceHost else { return nil }
        record(host, shownFor: ready)
        return wireGuardConfig(for: ready, host: host)
    }

    /// Where a code shown for `ready` points, mixed once two point elsewhere. By the key, not the
    /// address: a new code can take the same address.
    private func record(_ host: String, shownFor ready: WireGuardSetup.Ready) {
        if let given = codeGiven, given.key == ready.publicKey {
            codeGiven = (ready.publicKey, host, given.mixed || given.host != host)
        } else {
            codeGiven = (ready.publicKey, host, false)
        }
    }

    /// The config of Add a device's Android QR code and shared file: always 172.20.10.1. WireGuard for
    /// Android was reported not to look the iPhone's name up (#65), and Android takes IPv4 on the
    /// hotspot, also on a carrier that gives the iPhone IPv6 only. Not recorded for `claimReady` there:
    /// the device connects over IPv4, which saves 172.20.10.1 anyway, and showing this code must not
    /// mark the other one mixed. On Wi-Fi it is: the other code may name the iPhone, and a connection
    /// can't tell which one was scanned.
    func androidConfig(for ready: WireGuardSetup.Ready) -> String {
        if case let .wifi(network) = mode {
            record(network.address, shownFor: ready)
            return devices.setup.clientConfig(for: ready, host: network.address)
        }
        return devices.setup.clientConfig(for: ready, host: Hotspot.host)
    }

    /// A config that names the iPhone carries the IPv6 address Tether listens on too, as a comment, for
    /// a device that can't look .local names up (Linux without nss-mdns, a travel router). Only that
    /// address: one from an earlier cellular session is gone. Never 172.20.10.1, which a Mac, an iPhone
    /// or an iPad gets no IPv4 for on that hotspot (#58).
    private func wireGuardConfig(for ready: WireGuardSetup.Ready, host: String?) -> String? {
        var fallback: String?
        if host.map(HostName.isName) == true {
            if case let .wifi(network) = mode { fallback = network.address } else { fallback = listeningIPv6 }
        }
        return host.map { devices.setup.clientConfig(for: ready, host: $0, fallback: fallback) }
    }

    /// A page that listens again logs its next failure. The devices reach the page's port only where
    /// Tether's page listens: where it failed, another app may have the port (#27). Each WireGuard
    /// start is followed by a page start, which says again once it listens.
    private func pageChanged() {
        if page.listening { pageHandler.listening() }
        server.setPage(page.readyHosts)
        willChange() // Add a device shows the PAC's address only where the page is ready
    }

    private func pageFailed(_ error: Error) {
        if let line = pageHandler.failed("\(error)") { log(line) }
    }

    /// The config page's answer, see `ConfigPageHandler`. A download adds the device: it's listed,
    /// and the next device gets a new key, so two devices that download never share one. A device
    /// that never connects shows as Not connected, and can be removed like any other.
    func pageResponse(_ request: ConfigPage.Request, from client: String, language: String = "en") -> ConfigPage.Response {
        followAddWindow() // by the clock, not only at the watcher's last round
        // No page on a Wi-Fi network: a connection accepted on the hotspot can outlive it.
        guard !onWiFi else { return ConfigPage.notFound }
        let ready = wireGuardReady
        let now = self.now()
        let host = host(reachedFrom: client)
        // Read now: only the on-screen sampler keeps the knock, and the counts can be 20 s old.
        let snap = server.snapshot()
        activity.read(snap.peers, at: now)
        let live = unpaused(Set(snap.peers.keys)).filter { activity.live($0, at: now) }
        let inputs = ConfigPageHandler.Inputs(letIn: readyLetIn, onScreen: sceneActive, ready: ready, host: host,
                                              config: ready.flatMap { wireGuardConfig(for: $0, host: host) },
                                              stale: snap.recentStale, hosts: boundHosts, now: now, nonce: ConfigPage.newNonce(),
                                              live: live.compactMap { PeerStats.address(snap.peers[$0]?.endpoint) },
                                              localNetworks: !blockLocal(), language: language)
        switch pageHandler.answer(request, from: client, inputs) {
        case let .answer(response):
            return response
        case let .download(ready, host, config):
            guard devices.claimReady(address: ready.address, host: host, replacing: replacing) else {
                log("WireGuard: \(client) asked for the config, but the new device couldn't be saved")
                return ConfigPage.page(.noConfig, status: .unavailable, language: language)
            }
            log("WireGuard: \(client) downloaded the config from the page")
            let ended = finishClaim()
            // By its address: a device given a new config keeps its own id, not the code's.
            let name = devices.setup.peers.first { $0.address == ready.address }?.name ?? ""
            let response = ConfigPage.config(config, fileName: WireGuardSetup.fileName(for: name))
            pageHandler.downloaded(response, by: client, nonce: request.nonce, host: host, at: now, endedWindow: ended)
            return response
        }
    }

    /// On a memory warning.
    func freeMemory() {
        server.freeMemory()
    }

    private func publishSetup() {
        let notified = Set(notifiedPeers.map(\.id))
        let peers = currentPeers
        if peers != wireGuardPeers { wireGuardPeers = peers }
        if devices.setup.proxy != proxy { proxy = devices.setup.proxy }
        if devices.setup.totalLimit != totalLimit { totalLimit = devices.setup.totalLimit }
        if devices.setup.guestNote != guestNote { guestNote = devices.setup.guestNote }
        keepUsageOfSetup()
        if devices.setup.ready != wireGuardReady { wireGuardReady = devices.setup.ready }
        publishReadyProblem()
        // Paused or removed, it's no drop to come: told now, as iOS may end Tether before the next round.
        if !notified.isSubset(of: notifiedPeers.map(\.id)) { tell(.devicesChanged) }
    }

    /// Usage saved before there was a total starts it from this period, and gets what only the history
    /// has, the removed devices' use, once that can be read. Saved at once, not only with the next
    /// read's save.
    private func seedTotalUsage() {
        guard devices.loaded, monthlyUsage.totalUnfinished else { return }
        let before = monthlyUsage
        monthlyUsage.seedTotal(usageHistory.history, at: now(), calendar: calendar)
        guard monthlyUsage != before else { return }
        usageUnsaved = true
        saveMonthlyUsage()
    }

    /// Drops the usage of devices the setup no longer has, and of `dropped`. Only from a setup that was
    /// read: a locked Keychain lists no devices, and that isn't a removal. The history by day keeps
    /// them all, and hears of the names here.
    private func keepUsageOfSetup(dropping dropped: [UUID] = []) {
        guard devices.loaded else { return }
        seedTotalUsage() // before anything is dropped
        let before = monthlyUsage
        let kept = Set(devices.setup.peers.map(\.id) + [devices.setup.ready?.id, devices.setup.proxy?.id].compactMap { $0 })
        monthlyUsage.keep(only: kept.subtracting(dropped))
        if monthlyUsage != before { usageUnsaved = true }
        usageHistory.rename(Dictionary(devices.setup.peers.map { ($0.id, $0.name) }) { $1 })
    }

    /// Why the next code can't be saved: on screen in plain words, and each new reason, a Keychain
    /// code say, once in the log. Also after a failed retry, which changes nothing else (#190).
    private func publishReadyProblem() {
        let reason = devices.readyError.map { "\($0)" }
        if reason != readyReason {
            readyReason = reason
            if let reason { log("WireGuard: the code for the next device can't be saved: \(reason)") }
        }
        // Each screen adds where to share the log from: Home has the button (#408).
        let readyProblem = reason.map { _ in String(localized: "The code for the next device can't be saved. Tether tries again by itself.", bundle: Copy.bundle) }
        if readyProblem != wireGuardReadyProblem { wireGuardReadyProblem = readyProblem }
    }

    /// What `applyPeers` last gave the server, see `checkLimits`.
    private var sentSetup: WireGuardSetup?

    /// The server lets in exactly the saved devices, and the ready one while the add window is open. If
    /// it refuses the new list, it starts again with the saved setup, and a start that fails leaves it
    /// stopped: a removed device is never let in, the problem shows, and the watcher tries again.
    /// On a full subnet the only free address is one a device just left, by a removal or a new config.
    /// It leaves the server's list first, which drops what was counted there, here and in Go, and only
    /// then does the next code take it, so that code doesn't start with those bytes.
    private func wireGuardPeersChanged() {
        if devices.loaded, devices.setup.ready == nil { applyPeers() }
        devices.prepareReady()
        applyPeers()
    }

    private func applyPeers() {
        checkWiFi()
        publishSetup()
        followTotalLimit()
        let setup = setupToSend()
        sentSetup = setup
        do {
            try server.setPeers(setup, dns: serverDNS, blockLocal: applyBlockLocal())
        } catch {
            log("WireGuard devices: \(error), restarting")
            // Never left running with the list from before: it may let in what this one keeps out.
            guard running, let boundHost, devices.loaded else {
                server.stop()
                tell(.serverFailed) // with the hotspot on, until a later round can start it
                return
            }
            startWireGuard(on: boundHost)
        }
    }

    /// Settings > Devices changed. Every device whose config names Tether's own address asks the new
    /// choice from its next lookup (#121).
    func dnsChanged() {
        wireGuardPeersChanged()
        // The carrier is measured against the DNS server: again, against a new one. Settings says this
        // each time it closes, so the same one keeps what it has.
        if CarrierQuality.target(for: dns()) != carrierTarget { carrierHidden() }
    }

    /// Always on a Wi-Fi network: the devices there aren't the iPhone's own, see `LocalNetworks`.
    private var blocksLocal: Bool { onWiFi || blockLocal() }

    private func applyBlockLocal() -> Bool {
        let blocked = blocksLocal
        blockedLocal = blocked
        return blocked
    }

    /// The choice can also change with no one in Settings: it counts as blocked until the Keychain can
    /// be read, see `KeptChoices`.
    private func followLocalNetworks() {
        if server.running, let blockedLocal, blocksLocal != blockedLocal { localNetworksChanged() }
    }

    /// Settings > local networks changed. Blocking them closes what the devices have open there (#230).
    func localNetworksChanged() {
        wireGuardPeersChanged()
    }

    /// A device is trying to connect with a config that no longer works (#89), by this session's clock.
    var showsStaleConfig: Bool { staleConfig?.shown(at: now()) ?? false }

    /// Reads the server's counters, every second on screen: which devices are connected, and the
    /// speeds from how far the counters moved since the last sample. A device that connected with
    /// the QR code is listed here, and the code changes for the next one.
    /// `snapshot()` reads a small JSON from Go, which is fine to do on the main actor.
    func sampleTraffic() {
        followAddWindow()
        let now = self.now()
        let day = calendar.startOfDay(for: now)
        if day != clockDay { clockDay = day }
        guard running else {
            // A new session starts with zero speeds and nobody connected.
            sampler.reset()
            speedHistory.reset()
            deviceSpeed.reset()
            if downSpeed != 0 { downSpeed = 0 }
            if upSpeed != 0 { upSpeed = 0 }
            tunnelsUp = []
            if !wireGuardConnected.isEmpty { wireGuardConnected = [] }
            let snap = server.snapshot() // a stopped server answers with what each device used
            if snap.peers != wireGuardPeerStats { wireGuardPeerStats = snap.peers }
            publishProxyStats(snap.proxy)
            if staleConfig != nil { staleConfig = nil }
            if !linkQuality.isEmpty { linkQuality = [:] }
            if carrierQuality != CarrierQuality() { carrierQuality = CarrierQuality() }
            checkLimits()
            return
        }
        if !carrierAsked { measureCarrier() }
        let snap = readServer(onScreen: true)
        deviceSpeed.read(watchedTraffic(snap), at: now)
        guard let speeds = sampler.sample(snap.totals, at: now) else { return } // nothing to compare with yet
        // Keep zero and unchanged readings too, so an idle graph still moves to the left.
        speedHistory.append(SpeedSample(at: now, up: speeds.up, down: speeds.down))
        // Only a change: every publish redraws every view that watches the model, each second (#166).
        if speeds.up != upSpeed { upSpeed = speeds.up }
        if speeds.down != downSpeed { downSpeed = speeds.down }
    }

    /// What each read of who is connected does, on screen (the sampler) or off (the watcher): a
    /// device that connected with the QR code is listed, and each connected device's config is
    /// known to point where Tether listens. Paused devices too: their tunnels reach Tether. Each
    /// device's count goes to `activity`.
    private func absorb(_ peers: [String: PeerStats], code: Data?) {
        claimReady(peers, code: code)
        rememberHosts(peers)
        activity.read(peers, at: now())
    }

    /// A device that connected with the QR code is listed, and the code changes for the next one.
    /// Not saved means not claimed: the next check tries again. A code that isn't on the server can't
    /// have connected, whatever an older read says. Nor can one newer than the read: `code` is the key
    /// of the one there was then, as a guest whose time is up since leaves its address to the next.
    private func claimReady(_ peers: [String: PeerStats], code: Data?, handshakeBy end: Date? = nil) {
        expireGuests()
        guard readyLetIn, let ready = wireGuardReady, ready.publicKey == code, let reached = peers[ready.address], reached.connected,
              // Handshake times come in whole seconds, so one in the window's last second can't be told
              // from one just after it: only an earlier second counts.
              end == nil || reached.lastHandshake.map({ $0 < end!.wholeSecondsDown }) ?? true,
              let reachedAt = address(reachedFrom: reached.endpoint) else { return }
        // A code that named the iPhone is saved on the name: over IPv6 a handshake can't tell them apart.
        // Without a record of where the code pointed (the sheet never showed it), on the address: a
        // device that has the name is then told it needs a new config after the address changes, until
        // it connects again, where a guess of the name would never tell one that has the address.
        let named = codeGiven.flatMap { $0.key == ready.publicKey && !$0.mixed && HostName.isName($0.host) && (reachedAt.contains(":") || onWiFi) ? $0.host : nil }
        guard devices.claimReady(address: ready.address, host: named ?? reachedAt, replacing: replacing, overWiFi: onWiFi) else { return }
        log(replacing == nil ? "WireGuard: a new device connected with the QR code" : "WireGuard: a device connected with its new config")
        finishClaim()
    }

    /// A device that is connected reaches Tether where its handshake came to, so its config points
    /// there, or at a name that leads there. Saved for a device saved before Tether kept where it
    /// points, and for one whose config was changed by hand to the new address. Not saved means the
    /// next read tries again. A device on the iPhone's name that reached the IPv6 address keeps the
    /// name: that's where its config points. So does one reached over Wi-Fi, where its Endpoint was
    /// changed by hand: the hotspot needs the name back.
    private func rememberHosts(_ peers: [String: PeerStats]) {
        guard running else { return }
        let onName = Set(devices.setup.peers.filter { $0.host.map(HostName.isName) == true }.map(\.address))
        var reached: [String: Set<String>] = [:]
        for (address, stats) in peers where stats.connected {
            guard let host = self.address(reachedFrom: stats.endpoint), !(onName.contains(address) && (host.contains(":") || onWiFi || !onIPv6OnlyCarrier)) else { continue }
            reached[host, default: []].insert(address)
        }
        var changed = false
        for (host, addresses) in reached where devices.point(addresses, at: host, overWiFi: onWiFi) { changed = true }
        if changed { publishSetup() }
    }

    /// The watcher's read in the background, where the sampler doesn't run: who is connected, for
    /// the notifications, and a device that connects then is listed too and the next one gets a new
    /// code. One small JSON from Go each round, which reads the handshakes every 10 seconds anyway.
    private func readInBackground() {
        guard running else {
            watchedConnected = []
            tunnelsUp = []
            publishProxyStats(ProxyStats(traffic: proxyStats.traffic))
            return
        }
        readServer(onScreen: false)
    }

    /// The sampler's read of a running server (on screen, every second) and the watcher's (off screen):
    /// who is connected, the proxy's stats (for the idle stop too), what `absorb` does and this
    /// month's counts. On screen it also publishes what the screen shows, off screen only who is
    /// connected, for the notifications. The add window, Shortcuts and the config page read the
    /// server for their own needs.
    @discardableResult
    private func readServer(onScreen: Bool) -> ServerSnapshot {
        let (code, reads) = (wireGuardReady?.publicKey, usageReads)
        let snap = server.snapshot()
        lastRead = snap
        connectedFromAnEndedRun = false
        tunnelsUp = snap.connected
        if onScreen {
            publishConnected()
            if snap.peers != wireGuardPeerStats { wireGuardPeerStats = snap.peers }
            if snap.stale != staleConfig { staleConfig = snap.stale }
            if snap.probes != linkQuality { linkQuality = snap.probes }
            var carrier = snap.carrier
            carrierRunning = carrier.measuring
            carrierKnew = carrierKnew.filter { [carrier.series, carrier.running].contains($0.key) }
            let running = carrier.measuring ? carrierKnew[carrier.running] : nil
            // The numbers with what their own series started with. With none yet, the running one's.
            if let known = carrier.at == nil ? running : carrierKnew[carrier.series] {
                (carrier.network, carrier.ipv6Only, carrier.throughVPN) = (known.network, known.ipv6Only, known.throughVPN)
            }
            carrier.measuringTarget = running?.target
            if let carrierNoAddress { carrier = carrierNoAddress }
            if carrier != carrierQuality { carrierQuality = carrier }
        } else {
            watchedConnected = unpaused(snap.connected)
        }
        publishProxyStats(snap.proxy)
        absorb(snap.peers, code: code)
        // A guest's time passing meanwhile had a newer read counted: after it, this one's lower counters
        // would look started over, and count again in full.
        countUsage(usageReads == reads ? snap : nil)
        return snap
    }

    // MARK: Devices not using Tether (#109)

    /// One round of the knock, every `HotspotNeighbors.every` while on screen, see `Model`. The knock
    /// waits up to `HotspotNeighbors.timeout` off the main actor, and a round that sharing stopping or
    /// Tether leaving the screen overtook is dropped, even if it's back on screen by then, and so is
    /// one a newer round overtook: coming on screen at launch starts the loop a second time.
    func knockNeighbors() async {
        guard sharing, !onWiFi, sceneActive, localNetworkIntroduced() else { return forgetNeighbors() }
        knockRun += 1
        let run = knockRun
        knocking?.cancel()
        let round = Task { [knocker] in
            await knocker.knock(HotspotNeighbors.addresses, ports: HotspotNeighbors.ports, timeout: HotspotNeighbors.timeout)
        }
        knocking = round
        let knocks = await withTaskCancellationHandler { await round.value } onCancel: { round.cancel() }
        guard run == knockRun else { return }
        neighborsAnswered(knocks)
    }

    /// Adds a round of knocks and publishes who isn't using Tether, only when that changed: every
    /// round would redraw the screen otherwise (#166). The demos call it with their own knocks.
    func neighborsAnswered(_ knocks: [HotspotKnock]) {
        guard sharing, !onWiFi, sceneActive else { return forgetNeighbors() }
        let now = self.now()
        neighbors.record(knocks, at: now)
        // Go names the proxy's devices without a time, the ones it served in the last 2 minutes
        // (servedFor in proxy.go) or that still have a connection open, so each counts as served now.
        // A device then counts as using Tether while Go lists it, and stops 2 minutes after its last
        // page and connection rather than the 3 minutes of `usingWithin`: close enough, with no
        // times of its own to keep here.
        let proxyClients = Dictionary(proxyStats.served.map { ($0, now) }, uniquingKeysWith: { a, _ in a })
        let list = neighbors.notUsingTether(wireGuard: wireGuardPeerStats, proxyClients: proxyClients, now: now)
        if list != notUsingTether { notUsingTether = list }
    }

    /// Sharing stopped or Tether left the screen: the list goes, and the next round starts from nothing.
    private func forgetNeighbors() {
        knockRun += 1
        knocking?.cancel()
        neighbors = HotspotNeighbors()
        if !notUsingTether.isEmpty { notUsingTether = [] }
    }

    // MARK: Data per month

    /// What the device used this month and last, as of now, see `MonthlyUsage`.
    func usage(of id: WireGuardSetup.Peer.ID) -> MonthlyUsage.Usage {
        followResetDay()
        return monthlyUsage.of(id, at: now(), calendar: calendar)
    }

    /// Whether there are days to export, for Settings (#348).
    var usageRow: UsageCSV.Row { UsageCSV.Row(usageHistory.history) }

    /// The CSV file of every device's days as of now, the removed ones' too (#348). Throws while the
    /// history can't be read, so a file never looks like nothing was used.
    func usageFile() throws -> (name: String, text: String) {
        guard let history = usageHistory.history else { throw CocoaError(.fileReadUnknown) }
        return (UsageCSV.fileName(at: now(), in: calendar.timeZone), UsageCSV.text(history))
    }

    /// What the device used each day, for its chart (#348), saved or not. Nil while the history can't
    /// be read, which isn't an empty one.
    func usageDays(of id: WireGuardSetup.Peer.ID) -> UsageDays? {
        usageHistory.history.map { UsageDays($0, of: id, at: now(), in: calendar.timeZone) }
    }

    /// The device's last handshake, kept through restarts and relaunches (#73). Nil for never, and for
    /// a device that hasn't connected since the version that started keeping it.
    func lastConnected(of id: WireGuardSetup.Peer.ID) -> Date? { monthlyUsage.lastConnected(id) }

    /// Where a connected device's last handshake came from, the address alone, for its screen (#73).
    /// Nil while it isn't connected, a paused one included, and while the server doesn't say.
    func connectsFrom(of id: WireGuardSetup.Peer.ID) -> String? {
        guard let peer = devices.setup.peers.first(where: { $0.id == id }), wireGuardConnected.contains(peer.address) else { return nil }
        return PeerStats.address(wireGuardPeerStats[peer.address]?.endpoint)
    }

    /// Measures a device's link to this iPhone (#378), when its screen shows and on Measure again. Only
    /// on screen while sharing, and only a connected device: nothing goes toward a paused, kept out
    /// or gone device's tunnel. `leftScreen` ends a running one.
    func measureLink(of id: WireGuardSetup.Peer.ID) {
        guard sharing, sceneActive, !blockedWithoutVPN, let peer = devices.setup.peers.first(where: { $0.id == id }),
              wireGuardConnected.contains(peer.address) else { return }
        server.probe(peer.address)
    }

    /// Measures this iPhone's link to the internet (#378) with pings to the devices' DNS server: once
    /// each time Tether comes on screen while sharing, at the sampler's first read, again after the
    /// server starts again, and on Measure again. Only while its card shows, see `carrierShown`, where
    /// it waits until the card is back. `leftScreen` ends a running one, and so does the card going.
    /// The hotspot on IPv6 says the carrier gives this iPhone no IPv4, which `onIPv6OnlyCarrier` alone
    /// may not know yet. Whether the pings go through a VPN is the route to the server's address: a VPN
    /// for the internet can leave it out, and a DNS app's tunnel can carry it alone.
    func measureCarrier() {
        guard carrierShown else { return }
        carrierAsked = true
        let target = CarrierQuality.target(for: dns())
        carrierTarget = target
        let knew = CarrierQuality(target: target, network: CarrierQuality.network(radio: radio()), ipv6Only: ipv6Hotspot,
                                  throughVPN: target.flatMap(vpnToward) != nil, noAddress: target == nil)
        guard let target else {
            carrierNoAddress = knew
            return
        }
        carrierNoAddress = nil
        let series = server.probeCarrier(target)
        // A request while one runs gets the running one's number: that one keeps what it started with.
        if series > 0, carrierKnew[series] == nil { carrierKnew[series] = knew }
        carrierRunning = series > 0
    }

    /// The carrier's card shows on Home: on screen and in front, where the status card says Sharing,
    /// or that no device is connected.
    private var carrierShown: Bool {
        sceneActive && homeInFront && !onWiFi && !totalBlocked
            && HomeStatus(localNetworkDenied: localNetworkDenied(), problem: wireGuardProblem, sharing: sharing,
                          blockedWithoutVPN: blockedWithoutVPN, onlyFamily: vpnOnlyFamily).showsCarrier
    }

    /// The card went while a series may run, or what it measures changed: the carrier's series ends,
    /// and the next sample once the card shows measures again.
    private func carrierHidden() {
        guard carrierAsked else { return }
        server.stopCarrier()
        carrierRunning = false
        carrierAsked = false
    }

    /// Local Network access was turned on or off, see `localNetworkDenied`.
    func localNetworkAccessChanged() {
        if localNetworkDenied() { carrierHidden() }
    }

    /// Adds what each device's counters grew by to this month, the proxy's too, and saves at most once
    /// a minute. A crash loses up to that minute, never counts anything twice. Nil for a read that a
    /// newer one overtook.
    private func countUsage(_ snap: ServerSnapshot?) {
        if let snap { recordUsage(snap, setup: devices.setup) }
        checkLimits()
        if usageSavedAt.map({ now().timeIntervalSince($0) >= 60 }) ?? true { saveMonthlyUsage() }
    }

    /// Adds what the counters grew by, with `setup` mapping the snapshot's addresses to devices: the
    /// one the server ran with.
    private func recordUsage(_ snap: ServerSnapshot, setup: WireGuardSetup) {
        usageReads += 1
        var ids: [String: WireGuardSetup.Peer.ID] = [:]
        for peer in setup.peers { ids[peer.address] = peer.id }
        if let ready = setup.ready { ids[ready.address] = ready.id }
        var counts: [WireGuardSetup.Peer.ID: TrafficTotals] = [:]
        var handshakes: [WireGuardSetup.Peer.ID: Date] = [:]
        for (address, stats) in snap.peers {
            guard let id = ids[address] else { continue }
            counts[id] = stats.traffic
            handshakes[id] = stats.lastHandshake
        }
        if let proxy = setup.proxy { counts[proxy.id] = snap.proxy.traffic }
        // Under the total's block a handshake gets nothing through, as with a pause.
        let paused = Set(setup.peers.filter { totalBlocked || $0.paused != nil }.map(\.id))
        followResetDay()
        let before = monthlyUsage
        let now = self.now()
        let added = monthlyUsage.record(counts, handshakes: handshakes, paused: paused, at: now, calendar: calendar)
        monthlyUsage.recordTotal(snap.totals, at: now, calendar: calendar)
        if monthlyUsage != before { usageUnsaved = true }
        recordHistory(added, setup: setup, at: now)
    }

    /// Files what a read added under its day (#348), by the names in `setup`. The ready device's waits
    /// until it's listed: before that it has no name, and one that takes a listed device's place is
    /// counted again in full under that device's id, see `MonthlyUsage.newCounters`. A code nobody was
    /// listed with takes its count with it, as in the month.
    private func recordHistory(_ added: [WireGuardSetup.Peer.ID: TrafficTotals], setup: WireGuardSetup, at now: Date) {
        var names: [WireGuardSetup.Peer.ID: String] = [:]
        for peer in setup.peers { names[peer.id] = peer.name }
        if let proxy = setup.proxy { names[proxy.id] = ProxyStatus.name }
        var used = readyUsage
        for (id, grown) in added { used[id, default: TrafficTotals()] += grown }
        readyUsage = used.filter { $0.key == setup.ready?.id }
        for (id, used) in used {
            if let name = names[id] { usageHistory.add(used, to: id, name: name, at: now, in: calendar.timeZone) }
        }
    }

    /// A schedule's window that holds is saved and shown at once, not only by the next read (#347):
    /// before a start, after a restore and as the proxy is turned on. The server gets its pause even
    /// when that fails, see `serverSetup`. With no schedule, the limits wait for their read.
    private func followSchedules() {
        let setup = devices.setup
        if setup.peers.contains(where: { $0.schedule != nil }) || setup.proxy?.schedule != nil { checkLimits() }
    }

    /// What pauses and resumes by itself, after every read: a timed pause's end (#312), the data limit
    /// and the schedule (#347). At 90% of its limit a device is told once, at its limit it's paused
    /// and told, unless it was resumed at its limit this month. A device paused at its limit connects
    /// again once it's under it: when the count resets, or with a higher limit or none. All of it is
    /// saved at once, so no device is let through between one rule and the next, and a save that
    /// fails leaves the pauses as they were, for the next round. Only a saved pause is told.
    /// `edit` goes into the same save, like a new schedule. False when nothing could be saved.
    /// The total limit is followed here too, whatever becomes of the save: it saves no pause.
    @discardableResult
    private func checkLimits(after edit: (inout WireGuardSetup) -> Void = { _ in }) -> Bool {
        guard devices.loaded else { return false }
        expireGuests() // first, so no rule below says anything about a guest that's gone
        followResetDay()
        followTotalLimit()
        let now = self.now()
        var next = devices.setup
        edit(&next)
        // A timed pause ends at the first round at or after its end, and a window that's over or gone
        // lets go, so the limit below counts them as not paused. A window that holds pauses last,
        // after the limit had its say: at both, it's paused at its limit.
        let over = LimitRules.timedPausesOver(limitDevices(of: next, at: now), at: now)
        for id in over { next.setPause(id, nil) }
        next.dropSchedules(at: now, calendar: calendar)
        var reached: [LimitRules.Device] = []
        for device in limitDevices(of: next, at: now) {
            switch LimitRules.action(for: device) {
            case .resume?:
                next.setPause(device.id, nil)
            case .pauseAtLimit?:
                next.setPause(device.id, .atLimit)
                reached.append(device)
            case .near?:
                guard let limit = device.limit else { continue }
                monthlyUsage.markNearTold(device.id, at: now, calendar: calendar)
                usageUnsaved = true
                alert(device.id, device.name, .near, used: device.used, limit: limit, now: now)
            case nil:
                break
            }
        }
        let scheduled = next.applySchedules(at: now, calendar: calendar)
        guard next != devices.setup else {
            // A hold that never got saved ends with its window too.
            if serverSetup != sentSetup { applyPeers() }
            return true
        }
        guard devices.update(next) else {
            applyPeers() // a window that just started still keeps it out, see `serverSetup`
            return false
        }
        for device in reached {
            guard let limit = device.limit else { continue }
            log("WireGuard: a device reached its limit and is paused until the count resets")
            alert(device.id, device.name, .reached, used: device.used, limit: limit, now: now)
        }
        if over.contains(where: { next.pause(of: $0) == nil }) { log("WireGuard: a timed pause ended") }
        if scheduled { log("WireGuard: a device is paused by its schedule") }
        wireGuardPeersChanged()
        publishConnected()
        return true
    }

    /// The devices and the proxy as `LimitRules` reads them, from `setup` and this period's counts.
    /// The proxy is named "Proxy" in the notifications.
    private func limitDevices(of setup: WireGuardSetup, at now: Date) -> [LimitRules.Device] {
        var list = setup.peers.filter { !isExpired($0) }.map { (id: $0.id, name: $0.name, paused: $0.paused, limit: $0.limit) }
        if let proxy = setup.proxy { list.append((proxy.id, ProxyStatus.name, proxy.paused, proxy.limit)) }
        return list.map { device in
            LimitRules.Device(id: device.id, name: device.name, paused: device.paused, limit: device.limit,
                              used: monthlyUsage.of(device.id, at: now, calendar: calendar).thisMonth.total,
                              resumedOver: monthlyUsage.resumedOver(device.id, at: now, calendar: calendar),
                              nearTold: monthlyUsage.nearTold(device.id, at: now, calendar: calendar))
        }
    }

    /// `id` is nil for the total of all traffic, which has no name.
    private func alert(_ id: WireGuardSetup.Peer.ID?, _ name: String, _ kind: LimitAlert.Kind, used: UInt64, limit: UInt64, now: Date) {
        let alert = LimitAlert(device: id, name: name, kind: kind, used: used, limit: limit, period: id == nil ? totalPeriod : period,
                               proxy: id != nil && id == devices.setup.proxy?.id)
        let all = limitAlerts + [alert]
        // The last 20, and the total's however many devices cross after it.
        limitAlerts = all.enumerated().filter { $0.element.device == nil || $0.offset >= all.count - 20 }.map(\.element)
    }

    // MARK: The total limit (#512)

    /// Told near the limit and at it, and from there until the count resets or a lift, nothing gets
    /// through, see `serverSetup`. It goes by all the server carried. No device is paused for it, so
    /// each one's own pause, schedule and limit go on underneath. The caller gives the server the
    /// change.
    private func followTotalLimit() {
        let now = self.now()
        let before = monthlyUsage
        monthlyUsage.followTotalPeriod(at: now, calendar: calendar)
        if monthlyUsage != before {
            usageUnsaved = true
            saveMonthlyUsage()
        }
        var blocked = false
        if let limit = devices.setup.totalLimit {
            let used = monthlyUsage.total(at: now, calendar: calendar).thisMonth.total
            func marked(_ mark: KeyPath<MonthlyUsage.TotalMarks, MonthlyUsage.Day?>) -> Bool {
                monthlyUsage.totalMarked(mark, for: limit, at: now, calendar: calendar)
            }
            func tellOnce(_ mark: WritableKeyPath<MonthlyUsage.TotalMarks, MonthlyUsage.Day?>, _ kind: LimitAlert.Kind) {
                guard !marked(mark) else { return }
                monthlyUsage.markTotal(mark, for: limit, at: now, calendar: calendar)
                usageUnsaved = true
                saveMonthlyUsage()
                alert(nil, "", kind, used: used, limit: limit, now: now)
            }
            switch LimitRules.total(limit: limit, used: used, lifted: marked(\.lifted), nearTold: marked(\.nearTold)) {
            case .pauseAtLimit?:
                blocked = true
                tellOnce(\.reachedTold, .reached)
            case .near?:
                tellOnce(\.nearTold, .near)
            default:
                break
            }
        }
        guard blocked != totalBlocked else { return }
        totalBlocked = blocked
        if blocked { carrierHidden() }
        log(blocked ? "the total data limit is reached, so nothing gets through" : "the total data limit no longer blocks")
        if blocked, !notifiedPeers.isEmpty { tell(.devicesChanged) } // no drops to come
        publishConnected()
    }

    /// The limit per month on everything through Tether, or nil for none. It counts at once, like a
    /// device's, and the same amount again changes nothing. False when it couldn't be saved: then the
    /// one before stays, with its lift.
    @discardableResult
    func setTotalLimit(_ limit: UInt64?) -> Bool {
        if devices.setup.totalLimit == limit { return true }
        guard devices.limitTotal(limit) else {
            log("WireGuard: the new total limit couldn't be saved")
            return false
        }
        monthlyUsage.clearTotalMarks()
        usageUnsaved = true
        saveMonthlyUsage()
        publishSetup()
        checkLimits()
        return true
    }

    /// Lets everything through again until the count resets, once the person confirmed it for `limit`
    /// and `period`, as the screen asked. Each device's own pause, schedule and limit stay. False when
    /// that isn't what blocks any more.
    @discardableResult
    func liftTotalLimit(_ limit: UInt64, in period: DateInterval) -> Bool {
        checkLimits() // the count can have reset since the last look
        guard totalBlocked, devices.setup.totalLimit == limit, totalPeriod == period else { return false }
        monthlyUsage.markTotal(\.lifted, for: limit, at: now(), calendar: calendar)
        usageUnsaved = true
        saveMonthlyUsage()
        log("the total data limit is lifted until the count resets")
        checkLimits()
        return true
    }

    /// All traffic through Tether this period and the last, the devices' and the proxy's.
    var totalUsage: MonthlyUsage.Usage {
        followResetDay()
        return monthlyUsage.total(at: now(), calendar: calendar)
    }

    /// The total limit was lifted for this period.
    var totalLifted: Bool {
        followResetDay()
        guard let limit = devices.setup.totalLimit else { return false }
        return monthlyUsage.totalMarked(\.lifted, for: limit, at: now(), calendar: calendar)
    }

    /// Also when sharing stops and when Tether leaves the screen, see `Model`.
    func saveUsage() {
        usageHistory.save(at: now(), in: calendar.timeZone)
        saveMonthlyUsage()
    }

    private func saveMonthlyUsage() {
        guard usageUnsaved, let usageDefaults else { return }
        monthlyUsage.save(to: usageDefaults)
        usageSavedAt = now()
        usageUnsaved = false
    }
}

private extension Date {
    /// This time with the fraction of a second dropped.
    var wholeSecondsDown: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded(.down)) }
}

/// Why WireGuard isn't running (M9), as the status card says it: the title is the reason, one line
/// says what to do, and a button where there's something to tap. The widgets show the title, the
/// Shortcuts replies the title and the line.
enum WireGuardProblem: Equatable {
    /// The Keychain is locked until the first unlock after a restart.
    case keysLocked
    /// The saved setup is there but this version can't decode it, see `WireGuardDevices.needsReset`.
    case keysUnreadable
    /// New keys couldn't be saved, see `WireGuardDevices.Unsaved`. `load()` tries again each round.
    case keysUnsaved
    /// Something else on this iPhone has UDP port 51820.
    case portTaken
    /// The server didn't start for another reason, which the log has.
    case couldNotStart

    /// What the status card's button does, see `action`.
    enum Action: Equatable {
        /// Start over with new keys, after the same question as before.
        case startOver
        /// Share the log, for a GitHub issue (`Copy.issuesLink`).
        case shareLog

        /// The button's words.
        var title: String {
            switch self {
            case .startOver: String(localized: "Start over with new keys", bundle: Copy.bundle)
            case .shareLog: String(localized: "Share the log", bundle: Copy.bundle)
            }
        }
    }

    /// As the app stores it for the widgets and the Live Activity.
    var widget: WidgetProblem {
        switch self {
        case .keysLocked: .keysLocked
        case .keysUnreadable: .keysUnreadable
        case .keysUnsaved: .keysUnsaved
        case .portTaken: .portTaken(port: "\(WireGuardSetup.port)")
        case .couldNotStart: .couldNotStart
        }
    }

    var title: String { widget.text }

    var line: String {
        switch self {
        case .keysLocked:
            String(localized: "iOS opens them after the first unlock since a restart. Tether tries again by itself. If this stays for a minute, restart the iPhone.", bundle: Copy.bundle)
        case .keysUnreadable: String(localized: "Start over with new keys. Every device has to be added again.", bundle: Copy.bundle)
        case .keysUnsaved, .couldNotStart: String(localized: "It tries again by itself. If this stays, share the log in a GitHub issue.", bundle: Copy.bundle)
        case .portTaken:
            String(localized: "Something else on this iPhone uses it. Turn off other VPN or WireGuard tunnels here, or restart the iPhone. Tether tries again by itself.", bundle: Copy.bundle)
        }
    }

    var action: Action? {
        switch self {
        case .keysUnreadable: .startOver
        case .keysUnsaved, .couldNotStart: .shareLog
        case .keysLocked, .portTaken: nil
        }
    }

    /// The title and the line as one text, for the Shortcuts replies.
    var text: String { String(localized: "\(title). \(line)", bundle: Copy.bundle) }
}

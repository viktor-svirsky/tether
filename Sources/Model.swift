// File map (all in Sources/):
//   TetherApp.swift     the @main App only
//   Model.swift         Model: what the screen and the Shortcuts actions see, and the timers
//   HotspotSession.swift  the hotspot lifecycle Model runs, Foundation only
//   Interfaces.swift    the hotspot address, the carrier and the VPN probe, Foundation only
//   AddWindow.swift     when the code behind Add a device works, by the clock, Foundation only
//   TrafficSampler.swift  the speeds from two reads of the counters, for Home and a device's screen, Foundation only
//   Traffic.swift       the server's byte counters, Foundation only
//   Format.swift        bytes and speeds as text
//   MainView.swift      MainView (the main screen), StatusCard, and the speeds
//   HomeStatus.swift    what the status card says, and the warnings and notes under it, Foundation only;
//     HomeNotes.swift shows those warnings and notes
//   LastStop.swift      the last stop, kept for a note on the main screen, Foundation only
//   DevicesView.swift   a device's own screen; DeviceScreenParts.swift has what it shares with the proxy's
//   WiFiViews.swift     sharing over Wi-Fi: its offer, confirmation, address, Stop, stopped card and a device's card
//   WiFiMode.swift      the Wi-Fi network, its offer, why sharing there ended and where its internet goes, Foundation only
//   HomeSections.swift  Add a device and the carrier on the main screen, and the status card's way out of a WireGuard problem
//   ProxyView.swift     the HTTP proxy's own screen (#78)
//   AddDeviceSheet.swift the steps to add a device, with the QR code for it
//   AddDeviceProgress.swift  how far adding a device has got, for the sheet, Foundation only
//   DeviceStatus.swift  what a device's row and screen say: connected, not, or paused, Foundation only
//   LinkQuality.swift   a device's link to this iPhone, as measured, and what its screen says of it, Foundation only
//   CarrierQuality.swift  this iPhone's link to the internet, as measured, and what the main screen says of it, Foundation only
//   ConfigPage.swift    the page on the hotspot that hands out the next device's config, and the proxy's PAC, Foundation only
//   ConfigPageHandler.swift  what the page answers to each request, Foundation only
//   ConfigPageServer.swift  serves that page on the hotspot address
//   AppExpiry.swift     when a sideloaded build stops opening, and the warning before it
//   LocalNetwork.swift  whether iOS lets Tether answer the devices (Local Network access)
//   LocalNetworkWarning.swift  why no device can connect while it's off, on the card and in Add a device
//   LocalNetworkIntro.swift  no check before the first launch's screen about it, Foundation only;
//     LocalNetworkIntroView.swift is that screen
//   Notices.swift       what to tell in a notification and when, and asking for permission, Foundation only
//   SettingsView.swift  the Settings sheet behind the ⋯ button, and the system's notification center;
//     NotificationsView.swift is its Notifications screen
//   KeptChoices.swift   three choices kept in the Keychain for an install that drops the settings, Foundation only
//   LogFile.swift       the log Settings shares, as a file
//   Backup.swift        the encrypted backup file of the devices' keys and the settings, Foundation only;
//     BackupView.swift has Settings' Back up and Restore sheets
//   CopiedToast.swift   "Copied" for a moment after a copy, on every screen that copies
//   DebugLog.swift      the log Settings shares, kept in a file, Foundation only
//   LogRedaction.swift  what each line of that log leaves out, Foundation only
//   Stats.swift         the anonymous stats' rows, as sent, and their words on screen, Foundation only;
//     StatsQueue.swift keeps the rows waiting, StatsSender.swift sends them once a day (both Foundation only),
//     StatsMetricKit.swift turns MetricKit's reports into rows, and StatsView.swift is the Stats screen.
//     StatsSession.swift has the session summary and daily rows, StatsRecorder.swift makes them (both Foundation only)
//   MonthlyUsage.swift  each device's data this month and last; UsageHistory.swift has it by day, in a file,
//     and UsageDays.swift the chart of those days (all Foundation only); UsageDaysView.swift draws it
//   UsageCSV.swift      those days as a CSV file (Foundation only); UsageFile.swift, what Settings shares
//   DemoMode.swift      fake app state for the UI tests, Debug builds only
//   Fakes.swift         the stand-in server, page and sound the tests and demos share, Debug builds only
//   Shortcuts.swift     the Shortcuts actions; ShortcutReply.swift has what they say, Foundation only
//   WireGuardSetup.swift  the hotspot address, WireGuard keys, devices and client configs, Foundation only
//   WireGuardServer.swift  runs the WireGuard server (WireGuard/, Go)
//   HostName.swift      the iPhone's name on the hotspot for configs on IPv6, by mDNS (#65)
//   KeepAlive.swift, KeepAlivePolicy.swift  the silent sound that keeps Tether running
//   WidgetState.swift   what the widgets show, Foundation only; TetherShared.swift has the Live
//     Activity's contents and the intent their buttons run. Both are also compiled into the widget
//     extension (Widgets/)
//   WidgetPublisher.swift  when the widgets and the Live Activity hear from Tether, Foundation only

// ActivityKit doesn't mark Activity Sendable, so without this Swift 6 rejects calling its own async
// update and end from the main actor, the only place Tether holds one (followLiveActivity).
@preconcurrency import ActivityKit
import Network
import OSLog
import SwiftUI
import UIKit
import WidgetKit

extension KeepAlive: KeepAliveSound {}

/// What SwiftUI observes. The decisions are in `HotspotSession`. This runs it on the watcher and the
/// sampler, tells it when the app comes on screen or leaves, and shows what it has.
@MainActor
final class Model: ObservableObject {
    /// The screen and the Shortcuts actions share it. An action can launch Tether in the
    /// background, with no screen, and this is all that runs then.
    static let shared = Model()

    // These forward to the session, which announces each change through `objectWillChange`.
    var running: Bool { session.running }
    var downSpeed: Double { session.downSpeed }
    var upSpeed: Double { session.upSpeed }
    var speedHistory: SpeedHistory { session.speedHistory }
    var deviceSpeed: DeviceSpeed { session.deviceSpeed }
    var wireGuardConnected: Set<String> { session.wireGuardConnected }
    var wireGuardPeers: [WireGuardSetup.Peer] { session.wireGuardPeers }
    var wireGuardPeerStats: [String: PeerStats] { session.wireGuardPeerStats }
    /// Each device's link to this iPhone (#378), see `HotspotSession.linkQuality`.
    var linkQuality: [String: LinkQuality] { session.linkQuality }
    /// This iPhone's link to the internet (#378), see `HotspotSession.carrierQuality`.
    var carrierQuality: CarrierQuality { session.carrierQuality }
    var wireGuardReady: WireGuardSetup.Ready? { session.wireGuardReady }
    var wireGuardReadyProblem: String? { session.wireGuardReadyProblem }
    var wireGuardDeviceProblem: HotspotSession.DeviceProblem? { session.wireGuardDeviceProblem }
    /// Guests whose time is up (#525), see `HotspotSession.timeUp`.
    var timeUp: Set<WireGuardSetup.Peer.ID> { session.timeUp }
    var guestProblem: HotspotSession.DeviceProblem? { session.guestProblem }
    /// The guests removed at their time (#525), until "Got it", see `HotspotSession.guestNote`.
    var guestNote: WireGuardSetup.GuestNote? { session.guestNote }
    /// See `HotspotSession.announceGuestNote`.
    func announceGuestNote() { session.announceGuestNote() }
    var wireGuardProblem: WireGuardProblem? { session.wireGuardProblem }
    var sharing: Bool { session.sharing }
    /// The HTTP proxy (#78), see `HotspotSession.proxy`. Paused, limited and counted by its id, like a device.
    var proxy: WireGuardSetup.Proxy? { session.proxy }
    var proxyStats: ProxyStats { session.proxyStats }
    var proxyProblem: String? { session.proxyProblem }
    /// For the Diagnostics screen in Settings (#256).
    var serverDiagnostics: ServerDiagnostics { session.serverDiagnostics }
    /// On, so it has a row under Devices.
    var proxyOn: Bool { proxy?.on == true }
    /// The devices on the hotspot that aren't using Tether (#109), see `HotspotSession.notUsingTether`.
    var notUsingTether: [String] { session.notUsingTether }
    var vpnInterface: String? { session.vpnInterface }
    var vpnOnlyFamily: Interfaces.Family? { session.vpnOnlyFamily }
    var blockedWithoutVPN: Bool { session.blockedWithoutVPN }
    /// The limit on everything through Tether (#512), see `HotspotSession.setTotalLimit`.
    var totalLimit: UInt64? { session.totalLimit }
    var totalBlocked: Bool { session.totalBlocked }
    var totalBlockedUntil: String? { session.totalBlockedUntil }
    var totalUsage: MonthlyUsage.Usage { session.totalUsage }
    func setTotalLimit(_ limit: UInt64?) -> Bool { session.setTotalLimit(limit) }
    func liftTotalLimit(_ limit: UInt64, in period: DateInterval) { session.liftTotalLimit(limit, in: period) }
    /// The count the total limit goes by, for the lift's confirmation.
    var totalPeriod: DateInterval { session.totalPeriod }
    /// When it starts over and how the screens call it, like `nextResetDay` and `usagePeriod`.
    var totalResetDay: String { LimitAlert.day(session.totalPeriod.end, calendar: .current) }
    var totalUsagePeriod: Format.Period { Format.period(session.totalPeriod, calendar: .current) }
    /// Near the total limit or lifted past it, for Home and Settings, see `HomeNote.total`.
    var totalNote: HomeNote? {
        HomeNote.total(limit: totalLimit, used: totalUsage.thisMonth.total, lifted: session.totalLifted, blocked: totalBlocked,
                       period: totalUsagePeriod, resets: totalResetDay)
    }
    /// At or below the low battery level and not charging, see `HotspotSession.belowBatteryStop`.
    var belowBatteryStop: BelowBatteryStop? { session.belowBatteryStop }
    /// The last stop, until "Got it", see `HotspotSession.lastStop`.
    var lastStop: LastStop? { session.lastStop }
    /// Stop was pressed while Tether was open, until "Got it", see `HotspotSession.stopIgnored`.
    var stopIgnored: Bool { session.stopIgnored }
    /// Wi-Fi mode, see `HotspotSession`. The address for Endpoint is `deviceHost`.
    var mode: SharingMode { session.mode }
    /// Where the devices' traffic goes on Wi-Fi with cellular data on, see `HotspotSession.checkCellular`.
    var cellularUse: CellularUse { session.cellularUse }
    var wifiOffer: WiFiOffer? { session.wifiOffer }
    var wifiEnded: WiFiEnd? { session.wifiEnded }
    var wifiSkipsDNS: Bool { session.wifiSkipsDNS }
    var wifiEndpoint: String? { session.wifiEndpoint }
    var wifiNameEndpoint: String? { session.wifiNameEndpoint }
    func usesName(_ peer: WireGuardSetup.Peer) -> Bool { session.usesName(peer) }
    var internetOverWiFi: Bool { session.internetOverWiFi }
    func hotspotEndpoint(of peer: WireGuardSetup.Peer) -> String { session.hotspotEndpoint(of: peer) }
    var usualHotspotEndpoint: String { session.usualHotspotEndpoint }
    var onWiFi: Bool { if case .wifi = mode { true } else { false } }
    /// How Wi-Fi sharing ended, for the card in the waiting hint's place. None once the hotspot takes over.
    var wifiStopped: WiFiEnd? { homeStatus == .waiting && wifiEnded != .hotspot ? wifiEnded : nil }
    /// The proxy, while it has a row: on, and not on Wi-Fi, where there's none.
    var shownProxy: WireGuardSetup.Proxy? { proxyOn && !onWiFi ? proxy : nil }
    /// Only share through a VPN, as the session reads it.
    var onlyThroughVPN: Bool { choices.onlyThroughVPN }
    @discardableResult func approveWiFi(_ offer: WiFiOffer) -> Bool { session.approveWiFi(offer) }
    func stopWiFi() { session.stopWiFi() }
    func dismissWiFiEnded() { session.dismissWiFiEnded() }

    /// What the status card says (H1, M9), see `HomeStatus`.
    var homeStatus: HomeStatus {
        HomeStatus(localNetworkDenied: localNetworkDenied, problem: wireGuardProblem, sharing: sharing,
                   blockedWithoutVPN: blockedWithoutVPN, onlyFamily: vpnOnlyFamily, totalBlockedUntil: totalBlockedUntil,
                   using: usingTether)
    }

    /// See `HotspotSession.usingTether`.
    var usingTether: UsingTether { session.usingTether }

    /// The warnings and notes between the status card and Devices, unsorted: `HomeNote.fold` orders them (M13).
    var homeNotes: [HomeNote] {
        var notes: [HomeNote] = []
        if sharing, let below = belowBatteryStop { notes.append(.lowBattery(below.text)) }
        if staleConfigShown { notes.append(.staleConfig) }
        if let expiryWarning { notes.append(.expiry(expiryWarning)) }
        if let totalNote { notes.append(totalNote) }
        if let lastStop { notes.append(.lastStop(lastStop)) }
        if let guestNote { notes.append(.guestEnded(guestNote)) }
        if stopIgnored { notes.append(.stopIgnored) }
        // Only while it can still be answered: Allow in Settings answers it too.
        if offersNotifications, noticePermission == .notAsked { notes.append(.offerNotifications) }
        if showsStatsNote { notes.append(.statsOn) }
        return notes
    }

    /// A note's words, on the demo's clock in a demo, like `lastConnected`.
    func text(of note: HomeNote) -> String {
        note.text(now: screenNow, calendar: .current)
    }

    /// "Got it" on a note, or "Not now" on the one that offers notifications, which hides it for good.
    func dismiss(_ note: HomeNote) {
        switch note {
        case .lastStop: session.dismissLastStop()
        case .guestEnded: session.dismissGuestNote()
        case .stopIgnored: session.dismissStopIgnored()
        case .offerNotifications:
            NoticeOffer.decline(in: settingsDefaults)
            offersNotifications = false
        case .statsOn:
            // Only UserDefaults changes, so Home is told by hand. Answered is seen, however quickly.
            objectWillChange.send()
            stats.dismissNote()
        case .lowBattery, .staleConfig, .expiry, .totalNear, .totalLifted: break // they go once they're no longer true
        }
    }

    // MARK: Anonymous stats (#430, #431)

    /// The queue, the switch and the daily send. MetricKit fills it, see `StatsMetricKit`.
    let stats: StatsCenter
    private var metricKit: StatsMetricKit?
    /// Home's note shows in a demo that asks for it, see `DemoState.showsStatsNote`.
    private var demoShowsStatsNote = false

    /// The note on Home, once: stats on, a build that sends them, and after the Local Network screen.
    var showsStatsNote: Bool {
        stats.isOn && (stats.config != nil || demoShowsStatsNote) && !showsLocalNetworkIntro
            && !stats.noteDismissed
    }

    /// The switch in Settings and on the Stats screen.
    var statsOn: Bool { stats.isOn }

    /// Off deletes what was waiting and stops MetricKit's reports, see `StatsCenter.setOn`.
    func setStatsOn(_ on: Bool) {
        stats.setOn(on)
        choices.keep()
        if on { metricKit?.start() } else { metricKit?.stop() }
    }

    /// Turn off on Home's note: the switch goes off, and so does the note.
    func turnStatsOffFromNote() {
        // Answered is seen: turned on again later, stats can be sent without the note, which is gone.
        stats.dismissNote()
        setStatsOn(false)
    }

    /// Home's note is in the list's visible part, and whether something covers Home or the app is in the background.
    /// Only a note in sight for a second counts as seen, and only then can stats be sent (#431).
    private var statsNoteOnScreen = false
    private var homeCovered = true
    private var homeActive = false

    func statsNote(onScreen: Bool) {
        statsNoteOnScreen = onScreen
        statsNoteSightChanged()
    }

    func home(covered: Bool, active: Bool) {
        homeCovered = covered
        homeActive = active
        statsNoteSightChanged()
    }

    private func statsNoteSightChanged() {
        let inSight = statsNoteOnScreen && !homeCovered && homeActive
        stats.noteInSight(inSight)
        guard inSight, !stats.sharingNoteShown else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(StatsCenter.noteSeenAfter))
            self?.stats.checkNoteSeen()
        }
    }

    /// Home's What's sent opens the Stats screen.
    @Published var showsStats = false

    /// When the last batch went: "Today at 9:12 AM", "Never", or "Off".
    var statsLastSent: String {
        stats.isOn ? Format.lastConnected(stats.lastSent, now: screenNow, calendar: .current) : String(localized: "Off", bundle: Copy.bundle)
    }

    /// MetricKit's reports, kept while stats are on, and a line in the log either way, so a phone can
    /// show whether they come at all.
    private func statsDelivered(_ deliveries: [StatsDelivery], line: String) {
        Self.append(line)
        for delivery in deliveries {
            stats.add(delivery.rows, from: delivery.begin)
        }
    }

    /// "Allow notifications" on Home's note (M7): the system's question, and the note goes.
    func allowNotificationsFromNote() {
        offersNotifications = false
        askForNotices()
    }

    /// See `HotspotSession.limitStanding(of:)`.
    func limitStanding(of id: WireGuardSetup.Peer.ID) -> LimitStanding { session.limitStanding(of: id) }

    /// iOS blocks Tether's replies to the devices, see `LocalNetworkCheck`. Checked while on screen.
    @Published private(set) var localNetworkDenied = false
    /// A device is trying to connect with a config that no longer works, see `HotspotSession.showsStaleConfig`.
    /// Its own, since it goes by the clock, a minute after the last knock, when nothing else changes.
    @Published private(set) var staleConfigShown = false
    private let localNetwork = LocalNetworkCheck()
    /// The screen before iOS asks for Local Network access. Every check goes through it, see `LocalNetworkIntro`.
    @Published private(set) var showsLocalNetworkIntro = false
    private lazy var localNetworkIntro = LocalNetworkIntro(defaults: .standard) { [weak self] in self?.localNetwork.start() }
    /// The hotspot was up at the watcher's last round, so the check runs again when it comes up.
    private var hotspotWasUp = false

    /// When this build stops opening, from its provisioning profile. Nil without one, and after a
    /// launch past its date, see `AppExpiry.known` (#424).
    private(set) var expiry: AppExpiry.Profile? = AppExpiry.known(AppExpiry.installed, launched: Date()) { didSet { refreshExpiryWarning() } }
    /// "Tether stops opening in 2 days ...", in the last three days before `expires`. Refreshed by
    /// the 1 s sampler, so it appears on time even on a screen where nothing else changes.
    @Published private(set) var expiryWarning: String?

    /// For the Settings sheet. Refreshed each time Tether comes on screen and when Settings opens, see `refreshNoticePermission`.
    @Published private(set) var noticePermission: NoticePermission = .notAsked
    /// Home offers notifications in a note (M7), see `NoticeOffer`.
    @Published private(set) var offersNotifications = false
    /// Where Settings saves the notification switches and the idle stop. A demo launch has its own, emptied at launch.
    let settingsDefaults: UserDefaults
    /// Puts back and keeps local networks, Only share through a VPN and stats, see `KeptChoices`.
    private let choices: KeptChoices
    private var notifier: Notifier
    private var closedAlarm = ClosedAlarm()
    private let noticeCenter: NoticeCenter
    private let poster: NoticePoster

    private let session: HotspotSession
    private static let logger = Logger(subsystem: "com.vsvirskyi.phoneshare", category: "tether")
    /// The log Settings shares, with the Go server's lines. A demo launch has its own, emptied at launch.
    nonisolated static let debugLog: DebugLog = {
        #if DEBUG
        if let demo = DemoState.fromLaunchArguments() { return demo.debugLog() }
        #endif
        return DebugLog(directory: DebugLog.defaultDirectory, source: WireGuardServer.takeLog)
    }()

    /// "1.1.0": the version people see, the one stats carry.
    nonisolated static var shortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// "1.1.0 (66)": the version people see, and the build number from the commit count.
    nonisolated static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    /// The log to share, as a file: what this build, iOS and iPhone are, then the lines.
    nonisolated static func writeLog() throws -> URL {
        try debugLog.writeExport(header: logHeader, to: FileManager.default.temporaryDirectory)
    }

    /// The log's first line, also on top of Diagnostics' Copy all: this build, iOS and the iPhone's model.
    nonisolated static var logHeader: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "Tether \(version), iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion), \(hardware)"
    }

    /// The iPhone's model, "iPhone17,1".
    nonisolated static var hardware: String {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    #if DEBUG
    /// Set in a demo launch (`-TetherDemo`, see DemoMode.swift). Nothing real runs then.
    private var demo: DemoState?
    /// The `settingsScreen` demo opens on the Settings sheet. The restore demos open their backup as
    /// a file tapped in Files, see `openBackup`.
    var opensSettings: Bool { demo?.scenario == .settingsScreen }
    /// The `replaceDevice` demo opens Add a device to give the Windows PC a new config (M1).
    var addDeviceReplaces: WireGuardSetup.Peer.ID? {
        demo?.scenario == .replaceDevice ? wireGuardPeers.first { $0.name == "Windows PC" }?.id : nil
    }
    /// Some demos open on the Add a device sheet, past its first question.
    var opensAddDevice: Bool { addDeviceOpensOn != nil }
    var addDeviceOpensOn: AddDeviceWay? {
        switch demo?.scenario {
        case .addDeviceScreen, .addDeviceComputer, .addDeviceComputerIPv6, .addDeviceNoAddress, .addDeviceWaiting, .addDeviceDone, .addDeviceDoneUnsaved, .replaceDevice: .wireGuard
        case .addDeviceProxy, .addDeviceProxyWorking, .addDeviceProxyOff: .proxy
        default: nil
        }
    }
    /// The `addDeviceComputer` demos open the sheet with Computer picked.
    var addDeviceStartsOnComputer: Bool { [.addDeviceComputer, .addDeviceComputerIPv6].contains(demo?.scenario) }
    /// In the `addDeviceWaiting` and `addDeviceDone` demos (and `addDeviceDoneUnsaved`), the sheet
    /// follows a listed device, as if it had just claimed the code: the Windows PC isn't connected,
    /// the iPad is.
    var addDeviceFollows: WireGuardSetup.Peer.ID? {
        let name = switch demo?.scenario {
        case .addDeviceWaiting: "Windows PC"
        case .addDeviceDone, .addDeviceDoneUnsaved: "iPad"
        default: ""
        }
        return wireGuardPeers.first { $0.name == name }?.id
    }
    #else
    var opensSettings: Bool { false }
    var addDeviceReplaces: WireGuardSetup.Peer.ID? { nil }
    var opensAddDevice: Bool { false }
    var addDeviceOpensOn: AddDeviceWay? { nil }
    var addDeviceFollows: WireGuardSetup.Peer.ID? { nil }
    var addDeviceStartsOnComputer: Bool { false }
    #endif

    init() {
        Self.append("Tether \(Self.version) launched")
        BackupExport.remove() // a backup left from the last run, see BackupSheet
        UsageCSV.removeFile() // the same for the days exported, see SettingsView
        #if DEBUG
        let demo = DemoState.fromLaunchArguments()
        let secrets: SecretStore = demo?.secrets() ?? KeychainSecrets()
        let choiceSecrets: SecretStore = demo?.choiceSecrets() ?? KeychainSecrets(service: KeptChoices.service)
        settingsDefaults = demo?.settingsDefaults() ?? .standard
        noticeCenter = demo?.noticeCenter() ?? SystemNoticeCenter(log: Self.append)
        #else
        let secrets: SecretStore = KeychainSecrets()
        let choiceSecrets: SecretStore = KeychainSecrets(service: KeptChoices.service)
        settingsDefaults = .standard
        noticeCenter = SystemNoticeCenter(log: Self.append)
        #endif
        choices = KeptChoices(defaults: settingsDefaults, store: choiceSecrets, log: Self.append)
        notifier = Notifier(defaults: settingsDefaults)
        // Only a release build has somewhere to send, from release.yml (#431).
        StatsQueue.deleteEarlier()
        #if DEBUG
        stats = StatsCenter(defaults: settingsDefaults, queue: demo?.statsQueue() ?? StatsQueue(url: StatsQueue.defaultURL),
                            config: nil, appVersion: Self.shortVersion, choiceKnown: choices.statsKnown, now: demo != nil ? DemoScenario.now : Date(), log: Self.append)
        #else
        stats = StatsCenter(defaults: settingsDefaults, queue: StatsQueue(url: StatsQueue.defaultURL),
                            config: StatsConfig(info: Bundle.main.infoDictionary), appVersion: Self.shortVersion, choiceKnown: choices.statsKnown, log: Self.append)
        #endif
        Self.settleLocalNetworks(choices, secrets: secrets) // before the session reads it (#230)
        poster = NoticePoster(center: noticeCenter)
        #if DEBUG
        session = demo?.makeSession(log: Self.append) ?? Self.session(secrets: secrets, settings: settingsDefaults, choices: choices)
        #else
        session = Self.session(secrets: secrets, settings: settingsDefaults, choices: choices)
        #endif
        choices.keep()
        session.willChange = { [weak self] in self?.objectWillChange.send() }
        session.announce = { text in
            // High priority, or a menu or screen that's closing talks over it.
            var spoken = AttributedString(text)
            spoken.accessibilitySpeechAnnouncementPriority = .high
            AccessibilityNotification.Announcement(spoken).post()
        }
        stats.willChange = { [weak self] in self?.objectWillChange.send() }
        #if DEBUG
        if let demo {
            self.demo = demo
            expiry = demo.expiry
            refreshExpiryWarning() // didSet doesn't run for a property set in its own class's init
            localNetworkDenied = demo.localNetworkDenied
            showsLocalNetworkIntro = demo.showsLocalNetworkIntro
            staleConfigShown = session.showsStaleConfig
            if demo.scenario == .notifying { postDemoNoticeInBackground() }
            offersNotifications = demo.offersNotifications
            demoShowsStatsNote = demo.showsStatsNote
            if let url = demo.openedBackup() { openBackup(url, inbox: DemoState.inbox) }
            return // no watcher, sampler or scene observers
        }
        #endif
        refreshExpiryWarning()
        ConfigFile.removeAll() // a config left by a crash while Add a device was open (#426)
        // With nowhere to send, MetricKit isn't asked at all: not even its counts reach the log.
        if stats.config != nil {
            metricKit = StatsMetricKit { [weak self] deliveries, line in self?.statsDelivered(deliveries, line: line) }
            if stats.isOn { metricKit?.start() }
        }
        let source = StatsSource(appVersion: Self.shortVersion, osVersion: "\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)",
                                 deviceType: Self.hardware)
        let recorder = StatsRecorder(center: stats, source: source, log: Self.append)
        session.onStats = { recorder.record($0, $1) }
        session.dnsChoice = { [settingsDefaults] in DNSChoice.saved(in: settingsDefaults) }
        let calls = SystemCalls()
        callWatch = CallWatch(calls: calls, cellular: Self.cellular, log: Self.append)
        session.callOn = { calls.calls.contains { !$0.ended } }
        session.localNetworkIntroduced = { [weak self] in !(self?.localNetworkIntro.shown ?? true) }
        observeScene()
        session.localNetworkDenied = { [weak self] in self?.localNetworkDenied ?? false }
        localNetwork.onChange = { [weak self] denied in
            self?.localNetworkDenied = denied
            self?.session.localNetworkAccessChanged()
            Self.append("Local Network access: \(denied ? "denied" : "allowed")")
        }
        showsLocalNetworkIntro = localNetworkIntro.shown
        if session.sceneActive { localNetworkIntro.check() }
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                self?.session.checkVPN()
                // And once more: iOS can say the network changed before a VPN has all its routes in,
                // IPv4 a moment before IPv6, and may not say it again.
                try? await Task.sleep(for: .seconds(2))
                self?.session.checkVPN()
            }
        }
        pathMonitor.start(queue: .main)
        wifiMonitor.pathUpdateHandler = { [weak self] path in
            // On the main queue, in the order iOS says it: a loss must not overtake the network before it.
            MainActor.assumeIsolated { self?.session.wifiPathChanged(WiFiPath(path)) }
        }
        wifiMonitor.start(queue: .main)
        session.onCellularWatch = { [weak self] on in self?.watchCellular(on) }
        cellularMonitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated { self?.session.cellularPathChanged(CellularUse.interface(path)) }
        }
        cellularMonitor.start(queue: .main)
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                self?.session.watch()
                self?.followChoices()
                Self.debugLog.takeSource() // the Go server's lines, also when Tether has nothing to say
                self?.checkLocalNetworkWhenTheHotspotComesUp()
                self?.publishWidgets()
                self?.notify()
                if let self { recorder.day(devices: self.session.backupSetup?.peers.count, expires: self.expiry?.expires, now: Date()) }
                self?.stats.sendIfDue()
                // The slack lets iOS wake the app for this together with other timers.
                let interval = KeepAlivePolicy.watchInterval(sceneActive: self?.session.sceneActive ?? false)
                try? await Task.sleep(for: interval.every, tolerance: interval.tolerance)
            }
        }
        if session.sceneActive {
            startSampler()
            startKnocking()
        }
    }

    /// See `LocalNetworks.settle`. It does nothing once the setting is saved.
    private static func settleLocalNetworks(_ choices: KeptChoices, secrets: SecretStore) {
        choices.settleLocalNetworks(introduced: UserDefaults.standard.bool(forKey: LocalNetworkIntro.key),
                                    savedSetup: { try secrets.load() })
    }

    /// Each watcher round: stats begin once the Keychain says whether they're on, and a choice that
    /// changed is copied there.
    private func followChoices() {
        if stats.waiting, choices.statsKnown {
            stats.choiceIsKnown()
            if stats.isOn { metricKit?.start() }
        }
        choices.keep()
    }

    /// What iOS says about the battery, for the low battery stop (#311). iOS reads nothing until
    /// monitoring is on, so it's on only while the setting isn't Never.
    private static func readBattery(monitor: Bool) -> LowBatteryStop.Battery {
        let device = UIDevice.current
        if device.isBatteryMonitoringEnabled != monitor { device.isBatteryMonitoringEnabled = monitor }
        guard monitor, device.batteryLevel >= 0 else { return .unknown }
        let percent = Int((device.batteryLevel * 100).rounded())
        switch device.batteryState {
        case .unplugged: return LowBatteryStop.Battery(percent: percent, charging: false)
        case .charging, .full: return LowBatteryStop.Battery(percent: percent, charging: true)
        case .unknown: return .unknown
        @unknown default: return .unknown
        }
    }

    /// The session with the real server, sound, page and hotspot.
    private static func session(secrets: SecretStore, settings: UserDefaults, choices: KeptChoices) -> HotspotSession {
        let addressKeeper = HotspotAddressKeeper(defaults: .standard)
        return HotspotSession(devices: WireGuardDevices(secrets: secrets), server: WireGuardServer(log: Self.append),
                       keepAlive: KeepAlive(log: Self.append), page: ConfigPageServer(),
                       sceneActive: UIApplication.shared.applicationState != .background,
                       hotspotAddress: addressKeeper.address,
                       carrierIPv6Only: Interfaces.carrierIPv6Only,
                       idleStopAfter: { IdleStop.After.saved(in: settings) },
                       lowBatteryStop: { LowBatteryStop.Level.saved(in: settings) },
                       battery: { readBattery(monitor: $0) },
                       dns: { DNSChoice.upstream(in: settings) },
                       blockLocal: {
                           settleLocalNetworks(choices, secrets: secrets) // once the Keychain can be read
                           return !LocalNetworks.allowed(in: settings)
                       }, usageDefaults: settings, usageHistory: UsageHistoryStore(url: UsageHistoryStore.defaultURL, log: Self.append),
                       noteDefaults: settings, settingsDefaults: settings,
                       resetDay: { ResetDay.saved(in: settings) }, hostName: MDNSHostName(log: Self.append), hadIPv6: addressKeeper.hadIPv6,
                       cellular: { "\(Interfaces.cellular(in: Interfaces.addresses())), \(cellular.dataLine())" },
                       radio: { radio.dataRadio },
                       internetVPN: { [noIPv6Route = Interfaces.IPv6NoRouteWatch()] in Interfaces.reading(nat64: WireGuardServer.nat64Prefix, noIPv6Route: noIPv6Route) }, vpnToward: { Interfaces.vpn(toward: $0) }, internetLeaves: { Interfaces.internetLeaves(from: $0) },
                       onlyThroughVPN: { choices.onlyThroughVPN },
                       useCellular: { settings.bool(forKey: HotspotSession.useCellularKey) },
                       pinReading: { Interfaces.pinReading() }, dataLine: { radio.dataLine },
                       wifiNetworks: Interfaces.ipv4Networks,
                       log: Self.append)
    }

    /// While sharing on Wi-Fi with cellular data on, in the background too: the watcher's rounds are
    /// too far apart to renew the server's decision, see `HotspotSession.checkCellular`.
    private func watchCellular(_ on: Bool) {
        cellularWatch?.cancel()
        cellularWatch = on ? Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: HotspotSession.cellularCheck, tolerance: .milliseconds(500))
                if !Task.isCancelled { self?.session.checkCellular() }
            }
        } : nil
    }

    /// Every second while the app is on screen. In the background nothing on screen needs it, so it stops.
    private func startSampler() {
        sampler?.cancel()
        sampler = Task { [weak self] in
            while !Task.isCancelled {
                self?.sampleTraffic()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Every 10 s while the app is on screen: who on the hotspot isn't using Tether, see
    /// `HotspotSession.knockNeighbors`. Only the Devices section shows it, and each round is 26 TCP
    /// connects that wake Tether and the hotspot's Wi-Fi, so like the sampler it stops off screen,
    /// where nobody sees the result, to save battery.
    private func startKnocking() {
        knocking?.cancel()
        knocking = Task { [weak self] in
            while !Task.isCancelled {
                await self?.session.knockNeighbors()
                try? await Task.sleep(for: .seconds(HotspotNeighbors.every))
            }
        }
    }

    /// Publishes only when the text changes, so the sampler doesn't redraw the screen every second.
    func refreshExpiryWarning(now: Date = Date()) {
        var now = now
        #if DEBUG
        if demo != nil { now = DemoScenario.now }
        #endif
        let warning = expiry.flatMap { AppExpiry.warning(expires: $0.expires, created: $0.created, now: now) }
        if warning != expiryWarning { expiryWarning = warning }
    }

    private var watcher: Task<Void, Never>?
    /// When the widgets and the Live Activity hear from Tether, see `publishWidgets`.
    private var widgets = WidgetPublisher()
    /// The Live Activity while sharing, see `followLiveActivity`.
    private var activity: Activity<TetherActivityAttributes>?
    private var activityFailure: String?
    /// One left by an earlier launch was looked for.
    private var activityAdopted = false
    private var toldNoGroup = false
    /// Logs the calls, see `CallWatch`.
    private var callWatch: CallWatch?
    /// Shared, so the call lines and the hotspot line number the lines the same way.
    private static let cellular = Cellular(radio: radio)
    /// The carrier's network on the main screen reads it too (#378).
    private static let radio = SystemRadio()
    /// Tells the session at once when the network changes, so Only share through a VPN pauses the
    /// devices as the VPN goes, not at the next round.
    private let pathMonitor = NWPathMonitor()
    /// The Wi-Fi network alone, for Wi-Fi mode: the general path follows the default route instead.
    private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    /// The cellular path, which iOS keeps up with Wi-Fi and a VPN on, for cellular data there.
    private let cellularMonitor = NWPathMonitor(requiredInterfaceType: .cellular)
    private var cellularWatch: Task<Void, Never>?
    private var sampler: Task<Void, Never>?
    private var knocking: Task<Void, Never>?

    /// After each watcher round: what to tell, see `Notifier`. In the background the round has just
    /// read who is connected, so this costs no more reads of the server. On screen, the first thing it
    /// would have told offers notifications on Home, see `NoticeOffer`.
    /// Gives the task that posts, nil when there's nothing to post.
    @discardableResult
    private func notify() -> Task<Void, Never>? {
        let notices = notifier.check(Notifier.Round(now: Date(), onScreen: session.sceneActive, hotspot: session.running,
                                                    sharing: session.sharing, devices: session.notifiedPeers,
                                                    connected: session.connectedNow, expires: expiry?.expires, installed: expiry?.created,
                                                    idleStopped: session.idleStopped, limitAlerts: session.limitAlerts,
                                                    keptOut: session.keptOut))
        if notifier.wouldTell { offerNotices() }
        let alarm = closedAlarm.check(now: Date(), sharing: session.sharing, on: NoticeKind.closed.isOn(in: settingsDefaults))
        if alarm != .none { poster.queue(alarm) }
        for notice in notices { Self.append(notice.logLine) }
        guard alarm != .none || !notices.isEmpty else { return nil }
        // An idle stop has just stopped the sound, and iOS suspends Tether soon after. Background time
        // lets the notice and the alarm's change get out first: a "Tether stopped sharing" left waiting
        // would show 3 minutes later.
        let background = BackgroundTime()
        return Task {
            await poster.post(notices)
            await poster.alarmDone()
            background.end()
        }
    }

    /// Home's note, once iOS was never asked and nobody said Not now. The permission is read again
    /// first: it may have changed in iOS Settings since Tether came on screen.
    private func offerNotices() {
        guard !offersNotifications else { return }
        Task {
            await refreshNoticePermission()
            if NoticeOffer.shows(wouldTell: true, permission: noticePermission, defaults: settingsDefaults) { offersNotifications = true }
        }
    }

    /// Shows the system's question if it was never answered, see `NoticePoster`.
    func askForNotices() {
        Task {
            await poster.askIfNotAsked()
            await refreshNoticePermission()
        }
    }

    func refreshNoticePermission() async {
        let permission = await noticeCenter.permission()
        if permission != noticePermission { noticePermission = permission }
    }

    #if DEBUG
    /// The `notifying` demo: it asks for permission on screen at launch, through the real notification
    /// center, and leaving the screen posts one notice there. A demo has no silent sound, so a
    /// background task keeps it running for that.
    private func postDemoNoticeInBackground() {
        askForNotices()
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let task = UIApplication.shared.beginBackgroundTask()
                Task {
                    await self.poster.post([DemoScenario.notice])
                    UIApplication.shared.endBackgroundTask(task)
                }
            }
        }
    }
    #endif

    /// See `HotspotSession.syncWithHotspot`.
    func syncWithHotspot() {
        session.syncWithHotspot()
    }

    /// Start on a widget, in Control Center or in Shortcuts, see `HotspotSession.wake`.
    @discardableResult
    func wake() -> Bool {
        #if DEBUG
        if demo != nil { return true }
        #endif
        return session.wake(byYou: true)
    }

    /// See `HotspotSession.refuseStartAtLowBattery`. A stop it makes is told and shown now, as a
    /// round's is: iOS can suspend Tether before the next round. What Start Tether says then, nil
    /// when it isn't refused.
    func refuseStartAtLowBattery() async -> String? {
        #if DEBUG
        if demo != nil { return nil }
        #endif
        guard let below = await session.refuseStartAtLowBattery() else { return nil }
        publishWidgets()
        _ = notify()
        return ShortcutReply.lowBatteryStart(below.level)
    }

    func shortcutState() -> ShortcutReply.State {
        session.shortcutState()
    }

    /// See `HotspotSession.shortcutDevices`.
    func shortcutDevices() -> [ShortcutReply.Device]? {
        session.shortcutDevices()
    }

    /// See `HotspotSession.shortcutPause`.
    func shortcutPause(_ id: WireGuardSetup.Peer.ID, named name: String, for length: WireGuardSetup.PauseLength) -> String {
        session.shortcutPause(id, named: name, for: length)
    }

    /// See `HotspotSession.shortcutResume`.
    func shortcutResume(_ id: WireGuardSetup.Peer.ID, named name: String) -> String {
        session.shortcutResume(id, named: name)
    }

    /// See `HotspotSession.stopNow`. Only from the background: with Control Center over the open app
    /// Tether is inactive, not gone, and closing Control Center would start it again. Home says so
    /// then (M11), see `HotspotSession.ignoreStop`. On a Wi-Fi network a Stop ends the approval, so
    /// it works on screen too.
    @discardableResult
    func stopNow() -> Bool {
        #if DEBUG
        if demo != nil { return false }
        #endif
        guard UIApplication.shared.applicationState == .background || session.stopsOnScreen else {
            session.ignoreStop()
            return false
        }
        return session.stopNow()
    }

    /// See `HotspotSession.shortcutStop`.
    func shortcutStop() -> ShortcutReply.State {
        session.shortcutStop { stopNow() }
    }

    /// Gives the widgets, the Control Center button and the Live Activity where Tether stands, through
    /// the app group, and asks iOS to redraw them only when it changed, for the battery. Each watcher
    /// round. When, `WidgetPublisher` decides.
    func publishWidgets() {
        guard let state = widgetStateNow() else { return }
        // A round that stopped sharing has stopped the sound too, and iOS suspends Tether soon after.
        // Background time lets the Live Activity's end get out first, as in `notify`.
        if let change = followLiveActivity(state, mayStart: session.sceneActive) {
            let background = BackgroundTime()
            Task {
                await change.value
                background.end()
            }
        }
        reloadWidgets(state, redrawnByIOS: nil)
    }

    /// The same after Start and Stop on a widget or in Control Center, see `WidgetButton`, and after
    /// Stop Tether in Shortcuts, which ran no button (nil). Everything is done before this returns:
    /// after Stop iOS suspends Tether, and what's left to a task would wait. That's the Live
    /// Activity's end, and the alarm for iOS closing Tether, which a Stop mustn't leave to ring.
    func publishWidgets(after button: WidgetButton?) async {
        guard let state = widgetStateNow() else { return }
        widgets.activityAsked()
        await followLiveActivity(state, mayStart: true)?.value
        await notify()?.value
        // Read again: a Start or a watcher round may have published a newer one while this waited.
        guard let latest = widgetStateNow() else { return }
        reloadWidgets(latest, redrawnByIOS: button)
    }

    private func widgetStateNow() -> WidgetState? {
        #if DEBUG
        if demo != nil { return nil }
        #endif
        // Running, but not for long: what Start Tether says in Shortcuts then (#164), so a Start on a
        // widget that couldn't keep Tether running says why it shows Stopped again.
        let cantStay: WidgetProblem? = session.running && !session.staysRunning ? .cantStay : nil
        return WidgetState(sharing: session.sharing && session.staysRunning, awake: session.awake, problem: session.wireGuardProblem?.widget ?? cantStay,
                           connected: session.connectedPeers.map { WidgetState.Device(id: $0.id, name: $0.name) },
                           vpn: session.vpnInterface != nil, blockedWithoutVPN: session.blockedWithoutVPN,
                           totalBlocked: session.totalBlocked ? true : nil, proxyInUse: session.proxyInUse ? true : nil)
    }

    private func reloadWidgets(_ state: WidgetState, redrawnByIOS button: WidgetButton?) {
        // The Live Activity needs no app group, the widgets do: without it there's nothing to write.
        guard SharedGroup.available else {
            if !toldNoGroup { Self.append("widgets: this install's signature has no app group (\(SharedGroup.id)), so they can't read Tether's state") }
            toldNoGroup = true
            return
        }
        let now = Date()
        let plan = widgets.widgets(state, now: now, redrawnByIOS: button)
        if plan.markAlive { WidgetState.markAlive(now) }
        if plan.save { state.save() }
        if plan.reloadWidgets { WidgetCenter.shared.reloadAllTimelines() }
        if plan.reloadControls { ControlCenter.shared.reloadAllControls() }
    }

    /// Carries out `WidgetPublisher.activity`. One left from before a relaunch is taken over, not
    /// doubled. Gives the task that ends or updates it, nil when there's none.
    @discardableResult
    private func followLiveActivity(_ state: WidgetState, mayStart: Bool) -> Task<Void, Never>? {
        if !activityAdopted {
            activityAdopted = true
            activity = Activity<TetherActivityAttributes>.activities.first { $0.activityState == .active || $0.activityState == .stale }
        }
        let shown = activity.map { WidgetPublisher.Shown(state: .init($0.activityState), facts: LiveActivityFacts($0.content.state), staleDate: $0.content.staleDate) }
        let plan = widgets.activity(shown, up: session.up, facts: LiveActivityFacts(state: state, sessionSharing: session.sharing),
                                    mayStart: mayStart, now: Date())
        if plan.forget { activity = nil }
        switch plan.action {
        case .none:
            return nil
        case .end:
            let ending = activity
            activity = nil
            return ending.map { ending in Task { await ending.end(nil, dismissalPolicy: .immediate) } }
        case let .update(facts, staleDate):
            guard let activity else { return nil }
            let fresh = ActivityContent(state: TetherActivityAttributes.ContentState(facts), staleDate: staleDate)
            return Task { await activity.update(fresh) }
        case let .start(facts, staleDate):
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return nil }
            do {
                let fresh = ActivityContent(state: TetherActivityAttributes.ContentState(facts), staleDate: staleDate)
                activity = try Activity.request(attributes: TetherActivityAttributes(), content: fresh)
                activityFailure = nil
            } catch {
                let failure = "Live Activity: \(error)"
                if failure != activityFailure { Self.append(failure) }
                activityFailure = failure
            }
            return nil
        }
    }

    func resetWireGuard() {
        session.resetWireGuard()
    }

    /// What a backup made now holds (#372), nil while the saved setup can't be read.
    func backupDocument() -> TetherBackup? {
        session.backupSetup.map {
            TetherBackup(setup: $0, settings: TetherBackup.Settings(from: settingsDefaults),
                         made: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)), app: Self.version)
        }
    }

    /// A backup file tapped in Files or Mail (#383), read, until Settings' Restore sheet takes it.
    @Published private(set) var openedBackup: RestoreFile?
    private var openingBackup = 0

    /// A file another app opens Tether with: Settings opens on Restore with it, as if it had been
    /// picked there. Anything but a file is left alone.
    func openBackup(_ url: URL, inbox: URL = Backup.inbox) {
        openingBackup += 1
        let opening = openingBackup
        Task {
            let file = await Task.detached(operation: { RestoreFile.opened(url, inbox: inbox) }).value
            // A slow read gives way to a file opened after it.
            guard opening == openingBackup, let file else { return }
            Self.append("restore: a file opened from another app")
            openedBackup = file
        }
    }

    /// A file picked in Settings takes Restore: one still being read from another app is dropped.
    func dropOpenedBackup() {
        openingBackup += 1
        openedBackup = nil
    }

    /// The opened file, once, for the Restore sheet.
    func takeOpenedBackup() -> RestoreFile? {
        defer { openedBackup = nil }
        return openedBackup
    }

    /// The count only: never names or keys (#162).
    func backupMade(devices: Int) {
        Self.append("backup made, \(devices) devices")
    }

    /// Back up and Restore need the saved setup read: not while the Keychain is locked, nor when this
    /// version can't decode it, which a newer Tether may (#372).
    var keysReadable: Bool { session.backupSetup != nil }

    /// What restoring `backup` would give here, and what it cuts off (#388), see
    /// `HotspotSession.restoring`. Nothing is cut off while the setup can't be read.
    func restoring(_ backup: TetherBackup) -> (setup: WireGuardSetup, cutOff: [TetherBackup.CutOff])? {
        session.restoring(backup)
    }

    /// Add a device's code works now, see `HotspotSession.addWindowOpen`: a restore ends it, and a
    /// device that scanned it but hasn't connected can't be listed (#388).
    var addCodeWorks: Bool { session.addWindowOpen }

    /// The settings a restore of `backup` changes here (#388).
    func settingsChanges(by backup: TetherBackup) -> [TetherBackup.Settings.Change] {
        let changes = backup.settings?.changes(from: settingsDefaults, vpn: vpnInterface != nil) ?? []
        let total = backup.totalLimitChange(from: totalLimit, used: totalUsage.thisMonth.total)
        return changes + [total].compactMap { $0 }
    }

    /// See `HotspotSession.restore`. The settings are written where Settings reads them.
    func restore(_ backup: TetherBackup, cutOff shown: [TetherBackup.CutOff]) -> HotspotSession.RestoreResult {
        defer { choices.keep() }
        return session.restore(backup, cutOff: shown)
    }

    func renameWireGuardDevice(_ id: WireGuardSetup.Peer.ID, to name: String) {
        session.renameWireGuardDevice(id, to: name)
    }

    /// The session's clock, see `HotspotSession.clockNow`.
    var clockNow: Date { session.clockNow }

    /// See `HotspotSession.pauseWireGuardDevice`.
    func pauseWireGuardDevice(_ id: WireGuardSetup.Peer.ID, for length: WireGuardSetup.PauseLength = .untilResumed) {
        session.pauseWireGuardDevice(id, for: length)
    }

    func resumeWireGuardDevice(_ id: WireGuardSetup.Peer.ID) {
        session.resumeWireGuardDevice(id)
    }

    /// See `HotspotSession.setSchedule`.
    func setSchedule(_ id: WireGuardSetup.Peer.ID, _ schedule: WireGuardSetup.Schedule?) { session.setSchedule(id, schedule) }

    /// See `HotspotSession.keepWireGuardDevice`.
    func keepWireGuardDevice(_ id: WireGuardSetup.Peer.ID, for length: WireGuardSetup.KeepLength) {
        session.keepWireGuardDevice(id, for: length)
    }

    /// See `HotspotSession.removeWireGuardDevice`.
    @discardableResult
    func removeWireGuardDevice(_ id: WireGuardSetup.Peer.ID) -> Bool {
        session.removeWireGuardDevice(id)
    }

    /// See `HotspotSession.setProxy`.
    func setProxy(on: Bool) { session.setProxy(on: on) }

    /// See `HotspotSession.openAddWindow`. With `replacing`, Add a device gives that device a new config (M1).
    func openAddWindow(replacing: WireGuardSetup.Peer.ID? = nil) {
        session.openAddWindow(replacing: replacing)
    }

    /// See `HotspotSession.closeAddWindow`.
    func closeAddWindow() {
        session.closeAddWindow()
    }

    var deviceHost: String? { session.deviceHost }
    var pageHosts: [String] { session.pageHosts }
    var pageReadyHosts: [String] { session.pageReadyHosts }

    /// See `HotspotSession.usage(of:)`.
    func usage(of id: WireGuardSetup.Peer.ID) -> MonthlyUsage.Usage { session.usage(of: id) }

    /// See `HotspotSession.usageRow`.
    var usageRow: UsageCSV.Row { session.usageRow }

    /// The CSV file to share, see `UsageFile`.
    func writeUsage() throws -> URL {
        let file = try session.usageFile()
        return try UsageCSV.write(file.text, named: file.name)
    }

    /// See `HotspotSession.usageDays(of:)`.
    func usageDays(of id: WireGuardSetup.Peer.ID) -> UsageDays? { session.usageDays(of: id) }

    /// "Today at 4:00 PM", or "Never": see `HotspotSession.lastConnected(of:)`. A demo goes by its own
    /// clock, like the expiry warning.
    func lastConnected(of id: WireGuardSetup.Peer.ID) -> String {
        Format.lastConnected(session.lastConnected(of: id), now: screenNow, calendar: .current)
    }

    /// Now, or the demo's clock in a demo.
    var screenNow: Date {
        #if DEBUG
        if demo != nil { return DemoScenario.now }
        #endif
        return Date()
    }

    /// See `HotspotSession.connectsFrom(of:)`.
    func connectsFrom(of id: WireGuardSetup.Peer.ID) -> String? { session.connectsFrom(of: id) }

    /// See `HotspotSession.measureLink(of:)`.
    func measureLink(of id: WireGuardSetup.Peer.ID) { session.measureLink(of: id) }

    /// See `HotspotSession.measureCarrier()`.
    func measureCarrier() { session.measureCarrier() }

    /// See `HotspotSession.homeInFront`.
    func homeInFront(_ inFront: Bool) { session.homeInFront = inFront }

    /// See `HotspotSession.setLimit`.
    func setLimit(_ id: WireGuardSetup.Peer.ID, _ limit: UInt64?) { session.setLimit(id, limit) }

    /// Settings > Devices changed, see `HotspotSession.dnsChanged`.
    func dnsChanged() { session.dnsChanged() }
    /// Settings > local networks changed, see `HotspotSession.localNetworksChanged`.
    func localNetworksChanged() {
        session.localNetworksChanged()
        choices.keep()
    }

    /// Settings > Only share through a VPN changed: it counts at once.
    func checkVPN() {
        session.checkVPN()
        choices.keep()
    }

    /// Settings: the cellular data switch changed: it counts at once.
    func checkCellular() {
        session.checkCellular()
    }

    /// See `HotspotSession.overLimit`.
    func overLimit(_ id: WireGuardSetup.Peer.ID) -> Bool { session.overLimit(id) }

    /// "1 December": see `HotspotSession.nextReset`.
    var nextResetDay: String { LimitAlert.day(session.nextReset, calendar: .current) }

    /// "this month", or "since Nov 15" with another reset day: see `Format.period`.
    var usagePeriod: Format.Period { Format.period(session.period, calendar: .current) }

    /// "Last month", or "Oct 15 to Nov 14" with another reset day: see `Format.lastPeriod`.
    var lastPeriodLabel: String { Format.lastPeriod(session.lastPeriod, calendar: .current) }

    /// Settings > Data changed the reset day, see `HotspotSession.resetDayChanged`.
    func resetDayChanged() { session.resetDayChanged() }

    /// See `HotspotSession.needsNewConfig`.
    func needsNewConfig(_ peer: WireGuardSetup.Peer) -> Bool {
        session.needsNewConfig(peer)
    }

    /// See `HotspotSession.newConfig`.
    func newConfig(_ peer: WireGuardSetup.Peer) -> HotspotSession.NewConfig? {
        // On Wi-Fi the device's screen says what to change instead, see `WiFiDeviceSection`.
        onWiFi ? nil : session.newConfig(peer)
    }

    func wireGuardConfig(for ready: WireGuardSetup.Ready) -> String? {
        session.wireGuardConfig(for: ready)
    }

    func androidConfig(for ready: WireGuardSetup.Ready) -> String {
        session.androidConfig(for: ready)
    }

    /// Continue on the screen before iOS asks: the check that makes it ask runs now.
    func finishLocalNetworkIntro() {
        showsLocalNetworkIntro = false
        #if DEBUG
        if demo != nil { return } // nothing real runs in a demo
        #endif
        localNetworkIntro.finish()
    }

    /// The hotspot is a local network iOS may ask about, so a check on screen runs again when it appears.
    private func checkLocalNetworkWhenTheHotspotComesUp() {
        let up = session.running
        defer { hotspotWasUp = up }
        if up, !hotspotWasUp, session.sceneActive { localNetworkIntro.check() }
    }

    /// The expiry warning and the session's sample, see `HotspotSession.sampleTraffic`.
    func sampleTraffic() {
        refreshExpiryWarning()
        session.sampleTraffic()
        refreshStaleConfig()
    }

    /// Logged once each time it shows, not at every knock.
    private func refreshStaleConfig() {
        let shown = session.showsStaleConfig
        guard shown != staleConfigShown else { return }
        staleConfigShown = shown
        if shown, let stale = session.staleConfig {
            Self.append("WireGuard: a device is trying to connect with a config that no longer works (\(stale.kind == .device ? "a device key Tether doesn't let in" : "made for other server keys"))")
        }
    }

    private func observeScene() {
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (Model) -> Void) {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            }
        }
        observe(UIApplication.didBecomeActiveNotification) { model in
            model.session.cameOnScreen()
            model.localNetworkIntro.check() // afresh, for a change made in Settings
            model.startSampler() // samples at once, then every second again
            model.startKnocking()
            // Before Settings opens, or it shows "Allow notifications" for a moment (#184).
            Task { await model.refreshNoticePermission() }
        }
        observe(UIApplication.willResignActiveNotification) { model in
            model.session.leftScreen()
            model.session.saveUsage() // iOS may end Tether in the background with no warning
            model.localNetwork.stop()
            model.sampler?.cancel()
            model.knocking?.cancel()
        }
        observe(UIApplication.didEnterBackgroundNotification) { $0.session.enteredBackground() }
        observe(UIApplication.willEnterForegroundNotification) { $0.session.enteringForeground() }
        observe(UIApplication.didReceiveMemoryWarningNotification) { $0.session.freeMemory() }
    }

    /// Time iOS gives Tether to finish something before it suspends it. Ended once: when the work is
    /// done, or when iOS says the time is up, since a task left running then gets the app killed.
    @MainActor private final class BackgroundTime {
        private var task: UIBackgroundTaskIdentifier = .invalid

        init() {
            // iOS calls this on the main thread.
            task = UIApplication.shared.beginBackgroundTask { [weak self] in MainActor.assumeIsolated { self?.end() } }
        }

        func end() {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
    }

    /// Internal log, read in Console.app, and the log Settings shares. The system log gets the
    /// redacted line too, or full addresses would end up in a sysdiagnose (#162).
    private static func append(_ s: String) {
        logger.info("\(LogRedaction.redact(s), privacy: .public)")
        debugLog.append(s)
    }
}

extension WidgetPublisher.ActivityState {
    init(_ state: ActivityKit.ActivityState) {
        switch state {
        case .active: self = .active
        case .stale: self = .stale
        case .dismissed: self = .dismissed
        default: self = .ended // .ended, and any iOS adds later: Tether doesn't hold on to it
        }
    }
}

extension LiveActivityFacts {
    init(_ content: TetherActivityAttributes.ContentState) {
        self.init(sharing: content.sharing, count: content.count, connected: content.connected, vpn: content.vpn,
                  blockedWithoutVPN: content.blockedWithoutVPN, totalBlocked: content.totalBlocked, problem: content.problem,
                  proxyInUse: content.proxyInUse)
    }
}

extension TetherActivityAttributes.ContentState {
    init(_ facts: LiveActivityFacts) {
        self.init(sharing: facts.sharing, count: facts.count, connected: facts.connected, vpn: facts.vpn,
                  blockedWithoutVPN: facts.blockedWithoutVPN, totalBlocked: facts.totalBlocked, problem: facts.problem,
                  proxyInUse: facts.proxyInUse)
    }
}

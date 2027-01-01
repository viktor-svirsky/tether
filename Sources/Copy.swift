import Foundation

/// Words the screens show that the UI tests check too, in one place so a change to one is a change to
/// both (#186). One wording per idea (#349): the screens, the widgets and the Shortcuts replies take
/// these, not their own spelling. Foundation only, and compiled into the UI tests and the widget
/// extension as well (project.yml), so nothing here can use another of Tether's types.
enum Copy {
    /// Where the translations are: the app's or the widgets' bundle, and in `swift test` the package's.
    /// Task-local so a test can put a made-up translation in its place.
    @TaskLocal static var bundle: Bundle = #bundle

    /// The language the words on screen are in: the bundle's, not the region's.
    static var language: String { bundle.preferredLocalizations.first ?? "en" }

    /// `points` of space between letters, or none where it pulls joined letters apart (Arabic, Hindi,
    /// Bengali) or spreads text that has no words (Chinese, Japanese, Korean).
    static func letterSpacing(_ points: Double, language: String = Copy.language) -> Double {
        ["ar", "hi", "bn", "zh", "ja", "ko"].contains(String(language.prefix { $0 != "-" })) ? 0 : points
    }

    /// Whether captions can be monospaced: not in Arabic, whose letters that font cuts apart.
    static func monospaces(language: String = Copy.language) -> Bool { !language.hasPrefix("ar") }

    /// The most lines a large title takes: one a word, so a long word shrinks instead of breaking.
    static func titleLines(_ title: String) -> Int {
        // Japanese and Chinese have no spaces and break anywhere: a long title there wraps too.
        let unspaced = title.unicodeScalars.filter { (0x3040...0x30FF).contains($0.value) || $0.properties.isIdeographic }.count
        return max(1, title.split(separator: " ").count, (unspaced + 5) / 6)
    }
    /// `body` with its words in English, for the log and what's copied for a bug report.
    static func inEnglish<T>(_ body: () throws -> T) rethrows -> T {
        try $bundle.withValue(english, operation: body)
    }
    /// The words in `language`, one the app is translated into, for what another device reads.
    static func words(in language: String) -> Bundle {
        language == "en" ? english : bundle.url(forResource: language, withExtension: "lproj").flatMap(Bundle.init(url:)) ?? english
    }
    private static let english = #bundle.url(forResource: "en", withExtension: "lproj").flatMap(Bundle.init(url:)) ?? Bundle()
    static var waitingForDevice: String { String(localized: "Waiting for a device on the hotspot", bundle: bundle) }
    /// The status card's line while sharing with no device added yet.
    static var noDeviceYet: String { String(localized: "No device is using Tether yet", bundle: bundle) }
    /// The same once a device or the proxy is added and none is connected.
    static var noDeviceConnected: String { String(localized: "No device connected", bundle: bundle) }
    static var notConnected: String { String(localized: "Not connected", bundle: bundle) }
    static var untilResumed: String { String(localized: "Until I resume it", bundle: bundle) }
    static var hotspotPath: String { String(localized: "Settings > Personal Hotspot > Allow Others to Join", bundle: bundle) }

    /// Only share through a VPN keeps the devices out (H1): the status title, and a device's or the
    /// proxy's screen.
    static var keptOut: String { String(localized: "Devices kept out", bundle: bundle) }
    static var keptOutTitle: String { String(localized: "Kept out", bundle: bundle) }
    /// The status card's link while devices are kept out, to the Settings sheet.
    static var openTetherSettings: String { String(localized: "Open Tether's Settings", bundle: bundle) }

    /// A device whose config no longer reaches this iPhone (M1): the button, and the end of the
    /// sentence on its row.
    static var giveNewConfig: String { String(localized: "Give it a new config", bundle: bundle) }
    /// A device's screen while it isn't connected (M1).
    static var notConnectedHint: String { String(localized: "On that device, join the hotspot and turn on its tunnel in WireGuard.", bundle: bundle) }

    /// How long a device stays (#525): the row on its screen and in Add a device, and the help under it.
    static var keepDevice: String { String(localized: "Keep this device", bundle: bundle) }
    /// Under Keep this device, by what's saved: what a guest's time does, or how to make one that stays a guest's.
    static func guestHelp(expires: Date?) -> String {
        expires == nil ? String(localized: "Choose a time to make this a guest device.", bundle: bundle)
            : String(localized: "After that time this config stops working and the device is removed. The proxy, if on, still lets anyone on the hotspot in.", bundle: bundle)
    }

    /// The label for a device's or the proxy's monthly cap (M4).
    static var dataLimit: String { String(localized: "Data limit", bundle: bundle) }
    /// The monthly limit on everything through Tether (#512): its row in Settings and in a restore.
    static var totalLimit: String { String(localized: "Total limit", bundle: bundle) }
    /// A device's or the proxy's row while the total limit is reached.
    static var keptOutTotal: String { String(localized: "Kept out, total limit", bundle: bundle) }
    /// `resets` is the day the count starts over, like "December 1".
    static func totalReached(until resets: String) -> String {
        String(localized: "The total data limit is reached, so nothing gets through until \(resets).", bundle: bundle)
    }
    /// The same beside a device's or the proxy's own pause.
    static func totalAlso(until resets: String) -> String {
        String(localized: "The total data limit also keeps it out until \(resets).", bundle: bundle)
    }

    /// A device's or the proxy's repeating pause (#347): its row and sheet.
    static var scheduleTitle: String { String(localized: "Schedule", bundle: bundle) }
    /// The proxy while no connection is open on it (M4).
    static var notInUse: String { String(localized: "Not in use", bundle: bundle) }
    /// The proxy's screen, under Pause (M4).
    static var proxyPauseFooter: String { String(localized: "Pause stops everything on it for a while, or until you resume it.", bundle: bundle) }
    /// The question before Turn off the proxy (M4).
    static var turnOffProxyTitle: String { String(localized: "Turn off the proxy?", bundle: bundle) }
    static var turnOffProxyMessage: String { String(localized: "Devices set to its server and port lose their connection, and ones set to its URL may go direct. Its data count and limit are kept.", bundle: bundle) }
    static var turnOffProxyButton: String { String(localized: "Turn Off", bundle: bundle) }
    /// Add a device's proxy steps (H5).
    static var turnOnProxy: String { String(localized: "Turn on the proxy", bundle: bundle) }
    static var resumeProxy: String { String(localized: "Resume the proxy", bundle: bundle) }
    static var proxyIsOn: String { String(localized: "The proxy is on. To turn it off, tap Proxy under Devices.", bundle: bundle) }

    /// The foot of Home while sharing (M11), in sentence text, read in one pass (#413).
    static var stopHint: String { String(localized: "To stop, turn off Personal Hotspot. Once you leave Tether, Stop on the widget or in Control Center works too.", bundle: bundle) }
    /// A note on Home: Stop on a widget or in Control Center was pressed while Tether was open (M11).
    static var stopIgnored: String { String(localized: "Stop does nothing while Tether is open. To stop, turn off Personal Hotspot.", bundle: bundle) }
    /// Every note on Home goes with this link, which takes it away (H3, M7, M11).
    static var gotIt: String { String(localized: "Got it", bundle: bundle) }
    /// The note on Home that offers notifications, instead of iOS asking by itself (M7).
    static var offerNotifications: String { String(localized: "Tether can tell you when a device connects or sharing stops.", bundle: bundle) }
    static var allowNotifications: String { String(localized: "Allow notifications", bundle: bundle) }
    static var notNow: String { String(localized: "Not now", bundle: bundle) }

    /// Where to send the log, under Share the log (M9). An address, the same in every language.
    static let issuesLink = "github.com/viktor-svirsky/tether/issues"
    /// What VoiceOver reads for `issuesLink`: the audit finds the address itself not human-readable.
    static var issuesLinkLabel: String { String(localized: "Tether's issues on GitHub", bundle: bundle) }

    /// What every copy button and copied row says for a moment (L4).
    static var copied: String { String(localized: "Copied", bundle: bundle) }

    /// The settings' titles in Settings, also in the list of what a restore changes (#388).
    static var idleStopSetting: String { String(localized: "Stop sharing when idle", bundle: bundle) }
    static var lowBatterySetting: String { String(localized: "Stop sharing at low battery", bundle: bundle) }
    static var resetDaySetting: String { String(localized: "Data counts reset on", bundle: bundle) }
    static var onlyThroughVPNSetting: String { String(localized: "Only share through a VPN", bundle: bundle) }
    /// Cellular data while sharing on Wi-Fi (#507): the switch there.
    static var useCellularSetting: String { String(localized: "Use cellular data", bundle: bundle) }
    /// The same switch in a restore's list, away from the Wi-Fi screens.
    static var useCellularChange: String { String(localized: "Use cellular data over Wi-Fi", bundle: bundle) }
    static var dnsSetting: String { String(localized: "DNS", bundle: bundle) }
    /// Under the Your devices header it reads as one sentence, its verb saying what on does (#413).
    /// iOS's own switch is "Local Network" (M3).
    static var localNetworksSetting: String { String(localized: "Reach the iPhone's Wi-Fi and VPN networks", bundle: bundle) }
    /// The same switch in a restore's list, where no header goes before it.
    static var localNetworksChange: String { String(localized: "Devices reach the iPhone's Wi-Fi and VPN networks", bundle: bundle) }
    /// The header over the notification switches.
    static var notifyMeWhen: String { String(localized: "Notify me when", bundle: bundle) }
    /// Under Restore when the devices here changed between its tap and the confirmation (#388): the
    /// list above it is the new one.
    static var restoreDevicesChanged: String { String(localized: "The devices here changed. Check the list, then tap Restore again.", bundle: bundle) }

    /// Anonymous stats (#430, #431): Home's note, the switch in Settings, and the Stats screen.
    static var statsNote: String { String(localized: "Tether sends anonymous stats, like crashes, how sharing went and a daily “Tether ran” row, to get more stable. Never addresses, sites or device names.", bundle: bundle) }
    static var statsSetting: String { String(localized: "Share anonymous stats", bundle: bundle) }
    static var statsSettingNote: String { String(localized: "Crashes, how sharing went and a daily “Tether ran” row. Never addresses, sites or device names.", bundle: bundle) }
    static var statsWhatsSent: String { String(localized: "What's sent", bundle: bundle) }
    static var statsTurnOff: String { String(localized: "Turn off", bundle: bundle) }
    static var statsTitle: String { String(localized: "Stats", bundle: bundle) }
    static var statsWaiting: String { String(localized: "Waiting to send", bundle: bundle) }
    static var statsWaitingHelp: String { String(localized: "Tether keeps these on the iPhone and sends them about once a day. Turning stats off deletes them.", bundle: bundle) }
    static var statsEmpty: String { String(localized: "Nothing yet. Stats are sent about once a day.", bundle: bundle) }
    static var statsOffQueue: String { String(localized: "Nothing. Stats are off, and what was waiting was deleted.", bundle: bundle) }
    static var statsOffDeletePending: String { String(localized: "Nothing is sent. Stats are off, and what was waiting is deleted as soon as the iPhone lets Tether.", bundle: bundle) }
    static var statsShowData: String { String(localized: "Show the data as sent", bundle: bundle) }
    static var statsLastSent: String { String(localized: "Last sent", bundle: bundle) }
    static var statsNeverSent: String { String(localized: "Never sent", bundle: bundle) }
    static var statsNever: String { String(localized: "Addresses, ports or hostnames, sites, what your devices send, device names, keys, configs, any ID of your iPhone or of you, exact times, location, your carrier.", bundle: bundle) }
    static var statsWhereTitle: String { String(localized: "Where it goes", bundle: bundle) }
    static var statsWhere: String { String(localized: "To Tether's own database on Supabase. The server keeps no address, but Supabase keeps it in its request logs for a while. Diagnostic reports (crashes, hangs, slow launches and the like) are deleted after 90 days; sharing summaries, the daily “Tether ran” rows and the daily counts of how Tether stopped after 180. Each batch goes with a random code of its own, so a batch sent again after its answer was lost is kept once; the server keeps only a scrambled form of the code, apart from the reports, for 17 days.", bundle: bundle) }
    /// Under Where it goes in a build that has nowhere to send, like one built from source.
    static var statsNowhere: String { String(localized: "This build has nowhere to send them, so nothing leaves the iPhone.", bundle: bundle) }
    /// The sentence the Help section's (i) gains.
    static var statsHelp: String { String(localized: "Anonymous stats help make Tether more stable. What's sent shows what's waiting to go.", bundle: bundle) }

    /// An address inside text that may run right to left, kept left to right.
    static func ltr(_ address: String) -> String { "\u{2066}\(address)\u{2069}" }

    /// Two parts of one list, "3 exits, 1 unexpected". Some languages have a comma of their own.
    static func listed(_ first: String, _ second: String) -> String {
        String(localized: "\(first), \(second)", bundle: bundle, comment: "Two parts of one list.")
    }

    /// Two sentences as one text. Some languages put no space between them.
    static func sentences(_ first: String, _ second: String) -> String {
        String(localized: "\(first) \(second)", bundle: bundle, comment: "Two sentences, one after the other.")
    }
}

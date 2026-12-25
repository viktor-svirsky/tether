import Foundation

/// Words the screens show that the UI tests check too, in one place so a change to one is a change to
/// both (#186). One wording per idea (#349): the screens, the widgets and the Shortcuts replies take
/// these, not their own spelling. Foundation only, and compiled into the UI tests and the widget
/// extension as well (project.yml), so nothing here can use another of Tether's types.
enum Copy {
    /// Where the translations are: the app's or the widgets' bundle, and in `swift test` the package's.
    static let bundle = #bundle
    static let waitingForDevice = "Waiting for a device on the hotspot"
    /// The status card's line while sharing with no device added yet.
    static let noDeviceYet = "No device is using Tether yet"
    /// The same once a device or the proxy is added and none is connected.
    static let noDeviceConnected = "No device connected"
    static let notConnected = "Not connected"
    static let untilResumed = "Until I resume it"
    static let hotspotPath = "Settings > Personal Hotspot > Allow Others to Join"

    /// Only share through a VPN keeps the devices out (H1): the status title, and a device's or the
    /// proxy's screen.
    static let keptOut = "Devices kept out"
    static let keptOutTitle = "Kept out"
    /// The status card's link while devices are kept out, to the Settings sheet.
    static let openTetherSettings = "Open Tether's Settings"

    /// A device whose config no longer reaches this iPhone (M1): the button, and the end of the
    /// sentence on its row.
    static let giveNewConfig = "Give it a new config"
    /// A device's screen while it isn't connected (M1).
    static let notConnectedHint = "On that device, join the hotspot and turn on its tunnel in WireGuard."

    /// The label for a device's or the proxy's monthly cap (M4).
    static let dataLimit = "Data limit"
    /// The proxy while no connection is open on it (M4).
    static let notInUse = "Not in use"
    /// The proxy's screen, under Pause (M4).
    static let proxyPauseFooter = "Pause stops everything on it for a while, or until you resume it."
    /// The question before Turn off the proxy (M4).
    static let turnOffProxyTitle = "Turn off the proxy?"
    static let turnOffProxyMessage = "Devices set to its server and port lose their connection, and ones set to its URL may go direct. Its data count and limit are kept."
    static let turnOffProxyButton = "Turn Off"
    /// Add a device's proxy steps (H5).
    static let turnOnProxy = "Turn on the proxy"
    static let resumeProxy = "Resume the proxy"
    static let proxyIsOn = "The proxy is on. To turn it off, tap Proxy under Devices."

    /// The foot of Home while sharing (M11), in sentence text, read in one pass (#413).
    static let stopHint = "To stop, turn off Personal Hotspot. Once you leave Tether, Stop on the widget or in Control Center works too."
    /// A note on Home: Stop on a widget or in Control Center was pressed while Tether was open (M11).
    static let stopIgnored = "Stop does nothing while Tether is open. To stop, turn off Personal Hotspot."
    /// Every note on Home goes with this link, which takes it away (H3, M7, M11).
    static let gotIt = "Got it"
    /// The note on Home that offers notifications, instead of iOS asking by itself (M7).
    static let offerNotifications = "Tether can tell you when a device connects or sharing stops."
    static let allowNotifications = "Allow notifications"
    static let notNow = "Not now"

    /// Where to send the log, under Share the log (M9).
    static let issuesLink = "github.com/viktor-svirsky/tether/issues"
    /// What VoiceOver reads for `issuesLink`: the audit finds the address itself not human-readable.
    static let issuesLinkLabel = "Tether's issues on GitHub"

    /// What every copy button and copied row says for a moment (L4).
    static let copied = "Copied"

    /// The settings' titles in Settings, also in the list of what a restore changes (#388).
    static let idleStopSetting = "Stop sharing when idle"
    static let lowBatterySetting = "Stop sharing at low battery"
    static let resetDaySetting = "Data counts reset on"
    static let onlyThroughVPNSetting = "Only share through a VPN"
    static let dnsSetting = "DNS"
    /// Under the Your devices header it reads as one sentence, its verb saying what on does (#413).
    /// iOS's own switch is "Local Network" (M3).
    static let localNetworksSetting = "Reach the iPhone's Wi-Fi and VPN networks"
    /// The same switch in a restore's list, where no header goes before it.
    static let localNetworksChange = "Devices reach the iPhone's Wi-Fi and VPN networks"
    /// The header over the notification switches.
    static let notifyMeWhen = "Notify me when"
    /// Under Restore when the devices here changed between its tap and the confirmation (#388): the
    /// list above it is the new one.
    static let restoreDevicesChanged = "The devices here changed. Check the list, then tap Restore again."

    /// Anonymous stats (#430, #431): Home's note, the switch in Settings, and the Stats screen.
    static let statsNote = "Tether sends anonymous stats, like crashes, how sharing went and a daily “Tether ran” row, to get more stable. Never addresses, sites or device names."
    static let statsSetting = "Share anonymous stats"
    static let statsSettingNote = "Crashes, how sharing went and a daily “Tether ran” row. Never addresses, sites or device names."
    static let statsWhatsSent = "What's sent"
    static let statsTurnOff = "Turn off"
    static let statsTitle = "Stats"
    static let statsWaiting = "Waiting to send"
    static let statsWaitingHelp = "Tether keeps these on the iPhone and sends them about once a day. Turning stats off deletes them."
    static let statsEmpty = "Nothing yet. Stats are sent about once a day."
    static let statsOffQueue = "Nothing. Stats are off, and what was waiting was deleted."
    static let statsOffDeletePending = "Nothing is sent. Stats are off, and what was waiting is deleted as soon as the iPhone lets Tether."
    static let statsShowData = "Show the data as sent"
    static let statsLastSent = "Last sent"
    static let statsNeverSent = "Never sent"
    static let statsNever = "Addresses, ports or hostnames, sites, what your devices send, device names, keys, configs, any ID of your iPhone or of you, exact times, location, your carrier."
    static let statsWhereTitle = "Where it goes"
    static let statsWhere = "To Tether's own database on Supabase. The server keeps no address, but Supabase keeps it in its request logs for a while. Diagnostic reports (crashes, hangs, slow launches and the like) are deleted after 90 days; sharing summaries, the daily “Tether ran” rows and the daily counts of how Tether stopped after 180. Each batch goes with a random code of its own, so a batch sent again after its answer was lost is kept once; the server keeps only a scrambled form of the code, apart from the reports, for 17 days."
    /// Under Where it goes in a build that has nowhere to send, like one built from source.
    static let statsNowhere = "This build has nowhere to send them, so nothing leaves the iPhone."
    /// The sentence the Help section's (i) gains.
    static let statsHelp = "Anonymous stats help make Tether more stable. What's sent shows what's waiting to go."
}

import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

/// The Settings sheet, opened with the ⋯ button on the main screen: when sharing stops while idle or at
/// low battery, the day the data counts reset, Only share through a VPN, the DNS server Tether asks
/// for the devices and whether they reach the iPhone's own networks, the way to the notification
/// switches (`NotificationsView`), the ways to wake Tether without opening it, the log to share for a
/// bug report, the server's counters (`DiagnosticsView`), and what this build is.
/// Paper and ink (#349): plain rows on the paper, one short line under a setting that needs it, and
/// each section's long help behind an (i).
struct SettingsView: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Read by `HotspotSession` each watcher round, see `IdleStop`.
    @AppStorage private var idleStopAfter: IdleStop.After
    /// Read by `HotspotSession` each watcher round, see `LowBatteryStop`.
    @AppStorage private var lowBatteryStop: LowBatteryStop.Level
    /// The day the counts and limits start over, 31 for the last day, see `ResetDay`.
    @AppStorage private var resetDay: Int
    /// Read by `HotspotSession` for each config it makes, see `DNSChoice`.
    @AppStorage private var dns: DNSChoice
    @AppStorage private var dnsOther: String
    @AppStorage private var dnsControlD: String
    /// Read by `HotspotSession` for each config it makes, see `LocalNetworks`.
    @AppStorage private var localNetworksAllowed: Bool
    /// Read by `HotspotSession.checkVPN`, which runs at once on a change.
    @AppStorage private var onlyThroughVPN: Bool
    /// The sections whose help shows, by the id of their help text.
    @State private var helpShown: Set<String> = []
    /// The Total limit menu's questions, and its last pick that couldn't be saved (#512).
    @State private var totalQuestions = LimitQuestions()
    @State private var totalFailed = false
    @State private var showDiagnostics = false
    @State private var showStats = false
    @State private var showNotifications = false
    /// Help > Start without opening Tether is open.
    @State private var wakeShown = false
    /// Backup (#372): the Back up sheet, the file picker, and the file picked to restore.
    @State private var backingUp = false
    @State private var picking = false
    @State private var restoring: RestoreFile?
    /// Its own ID each time, so the same file picked again is read again.
    @State private var pickedFile: PickedFile?
    /// The Notifications row's value. The switches are saved where `Notifier` reads them, which
    /// SwiftUI doesn't watch, so it's read again when their page closes and when iOS's answer changes.
    @State private var noticeSummary: String

    init(model: Model) {
        self.model = model
        _idleStopAfter = AppStorage(wrappedValue: .default, IdleStop.After.key, store: model.settingsDefaults)
        _lowBatteryStop = AppStorage(wrappedValue: .default, LowBatteryStop.Level.key, store: model.settingsDefaults)
        _resetDay = AppStorage(wrappedValue: ResetDay.default.day, ResetDay.key, store: model.settingsDefaults)
        _dns = AppStorage(wrappedValue: .default, DNSChoice.key, store: model.settingsDefaults)
        _dnsOther = AppStorage(wrappedValue: "", DNSChoice.otherKey, store: model.settingsDefaults)
        _dnsControlD = AppStorage(wrappedValue: "", DNSChoice.controlDKey, store: model.settingsDefaults)
        _localNetworksAllowed = AppStorage(wrappedValue: false, LocalNetworks.key, store: model.settingsDefaults)
        _onlyThroughVPN = AppStorage(wrappedValue: false, HotspotSession.onlyThroughVPNKey, store: model.settingsDefaults)
        _noticeSummary = State(initialValue: NoticeKind.summary(model.noticePermission, defaults: model.settingsDefaults))
    }

    var body: some View {
        NavigationStack {
            List {
                PaperTitle(String(localized: "Settings", bundle: Copy.bundle))
                whenToStop
                data
                vpn
                yourDevices
                notifications
                backup
                help
                about
            }
            .listStyle(.grouped)
            .listSectionSpacing(.compact)
            .paperList()
            .tint(Theme.ink)
            // The DNS field and its problem line come and go with the choice and what's typed.
            .animation(PaperMotion.change(reduceMotion: reduceMotion), value: dns)
            .animation(PaperMotion.change(reduceMotion: reduceMotion), value: DNSChoice.servers(typed: dnsOther) == nil)
            .animation(PaperMotion.change(reduceMotion: reduceMotion), value: DNSChoice.controlD(typed: dnsControlD) == nil)
            .paperNavigationBar(String(localized: "Settings", bundle: Copy.bundle))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Tether")
                        .monoCaps()
                        // Its own width: the bar gives a leading item less and cut it to "TET...".
                        .fixedSize()
                        .accessibilityHidden(true)
                }
                .sharedBackgroundVisibility(.hidden)
                // The system's close button: a tinted text button fails contrast on the glass.
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                        .accessibilityIdentifier("settings.done")
                }
            }
            .dataLimitQuestions($totalQuestions, totalChoice)
            .navigationDestination(isPresented: $showDiagnostics) { DiagnosticsView(model: model) }
            .navigationDestination(isPresented: $showNotifications) { NotificationsView(model: model) }
            .navigationDestination(isPresented: $showStats) { StatsView(model: model) }
            .sheet(isPresented: $backingUp) { BackupSheet(model: model) }
            // Any file: the first bytes say whether it's a backup.
            .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { picked in
                switch picked {
                case let .success(url):
                    model.dropOpenedBackup() // a file still being read from another app gives way to this one
                    pickedFile = PickedFile(url: url)
                case .failure:
                    model.dropOpenedBackup()
                    pickedFile = nil
                    restoring = RestoreFile(name: "", contents: .failure(.couldNotRead)) // a cancel doesn't come here
                }
            }
            .sheet(item: $restoring, onDismiss: readNoticeSummary) { RestoreSheet(model: model, file: $0) }
            // Read off the main thread, as Files may download it first. Settings closing or another
            // pick cancels it.
            .task(id: pickedFile?.id) {
                guard let url = pickedFile?.url else { return }
                let file = await Task.detached { RestoreFile.read(url) }.value
                guard !Task.isCancelled else { return }
                restoring = file
                pickedFile = nil // so the same file can be picked again
            }
        }
        // A backup tapped in Files or Mail (#383), and the restore demos' backup: the Restore sheet, as
        // for a file picked here. Back up and the picker close first. A Restore sheet that's up gives
        // way to it, as nothing is restored before its confirmation. After a moment, once Settings
        // or the sheet closing has finished moving.
        .task(id: model.openedBackup?.id) {
            guard model.openedBackup != nil else { return }
            backingUp = false
            picking = false
            pickedFile = nil // a pick still being read gives way to it
            try? await Task.sleep(for: .milliseconds(600))
            // Taken only now: Settings closed in the meantime cancels this, and leaves the file for the
            // next time it opens.
            guard !Task.isCancelled, let file = model.takeOpenedBackup() else { return }
            restoring = file
        }
        // Settings closed: the share sheet has its own copy of the days exported (#348).
        .onDisappear { UsageCSV.removeFile() }
        // Settings may have changed it while Tether was away.
        .task { await model.refreshNoticePermission() }
        .onChange(of: model.noticePermission) { readNoticeSummary() }
        .onChange(of: showNotifications) { if !showNotifications { readNoticeSummary() } }
    }

    private func readNoticeSummary() {
        noticeSummary = NoticeKind.summary(model.noticePermission, defaults: model.settingsDefaults)
    }

    /// A section's header. With `help`, the id of its help text, it has an (i) named `<info>.info`
    /// that shows and hides that text.
    private func header(_ title: String, help id: String? = nil, info: String = "") -> PaperHeader {
        guard let id else { return PaperHeader(title: title) }
        let shown = Binding { helpShown.contains(id) } set: { on in
            if on { helpShown.insert(id) } else { helpShown.remove(id) }
        }
        return PaperHeader(title: title, help: shown, id: info)
    }

    /// The section's help, once its (i) is on. `shownBy` is the (i)'s help id, when one (i) shows more
    /// than one text.
    @ViewBuilder private func helpText(_ text: String, id: String, shownBy: String? = nil) -> some View {
        if helpShown.contains(shownBy ?? id) {
            PaperHelp(text: text, id: id)
        }
    }

    /// A short line under a section that always shows, like what a switch does right now.
    private func note(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(Theme.secondary)
    }

    /// A value on the right of a row, in the secondary colour, and with `mark`, what the row opens
    /// after it (#411).
    private func row(_ title: String, value: String, mark: RowMark? = nil) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                Text(value)
                    .foregroundStyle(Theme.secondary)
                    .multilineTextAlignment(.trailing)
                    .contentTransition(.opacity)
                    .animation(PaperMotion.change(reduceMotion: reduceMotion), value: value)
                if let mark { RowMarkView(mark: mark) }
            }
        } label: {
            DashLabel(title)
        }
        .accessibilityElement(children: .combine)
    }

    /// A menu of choices, with the line that says what the setting does under its title.
    private func menu<Value: Hashable, Choices: View>(_ title: String, note: String, selection: Binding<Value>,
                                                      @ViewBuilder choices: () -> Choices) -> some View {
        Picker(selection: selection, content: choices) {
            DashLabel(title, note: note)
        }
        .pickerStyle(.menu)
        .tint(Theme.secondary)
    }

    private var whenToStop: some View {
        Section {
            helpText(Self.whenToStopHelp, id: "sharing.footer")
            menu(Copy.idleStopSetting, note: String(localized: "After no device is connected for this long.", bundle: Copy.bundle), selection: $idleStopAfter) {
                ForEach(IdleStop.After.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .accessibilityIdentifier("sharing.idleStop")
            menu(Copy.lowBatterySetting, note: String(localized: "Only while the iPhone isn't charging.", bundle: Copy.bundle), selection: $lowBatteryStop) {
                ForEach(LowBatteryStop.Level.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .accessibilityIdentifier("sharing.lowBattery")
        } header: {
            header(String(localized: "When to stop", bundle: Copy.bundle), help: "sharing.footer", info: "sharing")
        }
        .paperRow()
    }

    static var whenToStopHelp: String { String(localized: "Idle means no device is connected and nothing goes through the proxy. Stopping saves battery, and at low battery only happens while the iPhone isn't charging. When unplugged stops as soon as the iPhone is unplugged. Open Tether to share again, or run Start Tether from a Shortcuts automation for When Charger Is Connected.", bundle: Copy.bundle) }

    private var data: some View {
        Section {
            helpText(Self.dataHelp, id: "data.footer")
            menu(Copy.resetDaySetting, note: String(localized: "Set it to your plan's billing day.", bundle: Copy.bundle), selection: $resetDay) {
                ForEach(ResetDay.choices, id: \.self) { Text($0.label).tag($0.day) }
            }
            .accessibilityIdentifier("sharing.resetDay")
            // The screens show the new dates as soon as Settings closes (#187).
            .onChange(of: resetDay) { model.resetDayChanged() }
            total
            let usage = model.usageRow
            if usage == .ready {
                ShareLink(item: UsageFile(model: model), preview: SharePreview("Tether data per day")) {
                    DashLabel(UsageCSV.title, note: usage.note).rowMark(.share)
                }
                .accessibilityIdentifier("data.export")
            } else {
                // Nothing to share: words, not a button that does nothing.
                DashLabel(UsageCSV.title, note: usage.note)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("data.noExport")
            }
        } header: {
            header(String(localized: "Data", bundle: Copy.bundle), help: "data.footer", info: "data")
        }
        .paperRow()
    }

    /// The limit on everything through Tether (#512): what went through this period, the limit, and
    /// where it stands.
    @ViewBuilder private var total: some View {
        UsageCard(month: model.totalUsage.thisMonth, limit: model.totalLimit, period: model.totalUsagePeriod, resets: model.totalResetDay)
            .accessibilityIdentifier("data.total")
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        if let line = totalLine {
            Text(line)
                .font(.subheadline)
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("data.totalState")
        }
        DataLimitPicker(choice: totalChoice, questions: $totalQuestions, id: "data.totalLimit")
        Text("Counts uploads and downloads of all devices and the proxy, also over Wi-Fi, and of removed devices.")
            .font(.footnote)
            .foregroundStyle(Theme.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if totalFailed {
            problem(String(localized: "The new limit couldn't be saved.", bundle: Copy.bundle))
                .accessibilityIdentifier("data.totalProblem")
        }
    }

    private var totalChoice: DataLimitChoice {
        DataLimitChoice(name: "", limit: model.totalLimit, paused: nil, used: model.totalUsage.thisMonth.total,
                        resets: model.totalResetDay, total: true) { totalFailed = !model.setTotalLimit($0) }
    }

    /// That it's reached, lifted or near, in the status card's and Home's words.
    private var totalLine: String? {
        model.totalBlockedUntil.map { Copy.totalReached(until: $0) } ?? model.totalNote.map { model.text(of: $0) }
    }

    static var dataHelp: String { String(localized: "Data counts start again on this day each month. Set it to your plan's billing day so the limits match your carrier.", bundle: Copy.bundle) }

    private var vpn: some View {
        Section {
            helpText(Self.vpnHelp, id: "vpn.footer")
            Toggle(isOn: $onlyThroughVPN) { DashLabel(Copy.onlyThroughVPNSetting) }
                .toggleStyle(.ink)
                .onChange(of: onlyThroughVPN) { model.checkVPN() }
                .accessibilityIdentifier("vpn.only")
            // With the switch on and no VPN, it says the devices are kept out, right where it's turned on (M8).
            row(String(localized: "Now", bundle: Copy.bundle), value: VPNText.now(vpn: model.vpnInterface != nil, onlyFamily: model.vpnOnlyFamily, onlyThroughVPN: onlyThroughVPN))
                .accessibilityIdentifier("vpn.now")
        } header: {
            header(String(localized: "VPN", bundle: Copy.bundle), help: "vpn.footer", info: "vpn")
        }
        .paperRow()
    }

    static var vpnHelp: String { String(localized: "When it's on and no VPN carries this iPhone's internet, no device gets through. Tether pauses the devices when it sees the VPN go, which can take a few seconds. Turn a VPN on in its app, or with Set VPN in Shortcuts: Tether can't pick one.", bundle: Copy.bundle) }

    /// DNS and the iPhone's own networks: what the devices get. One (i) shows both helps.
    private var yourDevices: some View {
        Section {
            helpText(dns == .controlD && DNSChoice.controlD(typed: dnsControlD) != nil ? Self.controlDFooter : Self.footer,
                     id: "newDevices.footer")
            // On Wi-Fi local networks are closed whatever the switch says, and there's no page.
            helpText(model.onWiFi ? Self.localNetworksWiFiHelp : Self.localNetworksHelp, id: "localNetworks.footer", shownBy: "newDevices.footer")
            Picker(selection: $dns) {
                ForEach(DNSChoice.allCases, id: \.self) { Text($0.label).tag($0) }
            } label: {
                DashLabel(Copy.dnsSetting)
            }
            .pickerStyle(.menu)
            .tint(Theme.secondary)
            .accessibilityIdentifier("newDevices.dns")
            if model.wifiSkipsDNS {
                problem(String(localized: "That server is on this Wi-Fi, so sharing over Wi-Fi uses the default one.", bundle: Copy.bundle))
                    .accessibilityIdentifier("newDevices.wifiSkipsDNS")
            }
            if dns == .other {
                TextField("Server address", text: $dnsOther, prompt: Text("9.9.9.10").foregroundStyle(Theme.secondary))
                    .foregroundStyle(Theme.ink)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { model.dnsChanged() }
                    .accessibilityIdentifier("newDevices.other")
                if DNSChoice.servers(typed: dnsOther) == nil {
                    problem(String(localized: "One or two IPv4 addresses, like 9.9.9.10. Until then, Tether asks 1.1.1.1.", bundle: Copy.bundle))
                        .accessibilityIdentifier("newDevices.otherProblem")
                }
            }
            if dns == .controlD {
                TextField("Resolver ID or DoH link", text: $dnsControlD,
                          prompt: Text("Resolver ID or DoH link").foregroundStyle(Theme.secondary))
                    .foregroundStyle(Theme.ink)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { model.dnsChanged() }
                    .accessibilityIdentifier("newDevices.controlD")
                if DNSChoice.controlD(typed: dnsControlD) == nil {
                    problem(String(localized: "Your profile's resolver ID or DoH link, from Control D's dashboard. Until then, Tether asks 1.1.1.1.", bundle: Copy.bundle))
                        .accessibilityIdentifier("newDevices.controlDProblem")
                }
            }
            Toggle(isOn: $localNetworksAllowed) { DashLabel(Copy.localNetworksSetting) }
                .toggleStyle(.ink)
                // Turning it off closes what the devices have open there at once (#230).
                .onChange(of: localNetworksAllowed) { model.localNetworksChanged() }
                .accessibilityIdentifier("localNetworks.toggle")
        } header: {
            header(String(localized: "Your devices", bundle: Copy.bundle), help: "newDevices.footer", info: "newDevices")
        }
        .paperRow()
        // A device whose config names Tether asks the new choice from its next lookup. What's typed is
        // passed on when it's submitted or Settings closes, not each keystroke: every start of an ID
        // looks like one, and the devices' lookups would go to each in turn.
        .onChange(of: dns) { model.dnsChanged() }
        .onDisappear { model.dnsChanged() }
    }

    /// What's wrong with what's typed, and what Tether does until it's right. Not behind an (i).
    private func problem(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Theme.ink)
    }

    private static var footer: String { String(localized: "Your devices ask Tether, and Tether asks this server, so a change reaches them at once. A device whose DNS in WireGuard isn't 10.7.0.1 keeps its own: set it to 10.7.0.1 there, or add the device again. The server can see which sites your devices visit.", bundle: Copy.bundle) }
    private static var controlDFooter: String { String(localized: "Your devices ask Tether, and Tether asks your Control D profile over HTTPS. Pick the country sites see in Control D, under Redirect (a paid plan). A device whose DNS in WireGuard isn't 10.7.0.1 keeps its own: set it to 10.7.0.1 there. Control D can see which sites your devices visit.", bundle: Copy.bundle) }

    private static var localNetworksWiFiHelp: String { String(localized: "Over Wi-Fi, your devices reach only the internet, whatever this is set to.", bundle: Copy.bundle) }
    static var localNetworksHelp: String { String(localized: "Off: your devices reach the internet, but not the iPhone's Wi-Fi network, a VPN's private addresses or a Tailscale network. Tether's page still opens.", bundle: Copy.bundle) }

    /// One row to the switches' own page (M6), with how many are on, or why none can be delivered.
    private var notifications: some View {
        Section {
            Button { showNotifications = true } label: {
                row(String(localized: "Notifications", bundle: Copy.bundle), value: noticeSummary, mark: .page)
            }
            // A row, not a link: the title in ink.
            .foregroundStyle(Theme.ink)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.notifications")
        }
        .paperRow()
    }

    private var backup: some View {
        Section {
            helpText(BackupHelp.text, id: "backup.footer")
            Button { backingUp = true } label: {
                // Without the keys there's nothing to back up or to compare a backup with.
                DashLabel(String(localized: "Back up", bundle: Copy.bundle), note: model.keysReadable ? String(localized: "Your devices' keys and these settings, locked with a passphrase.", bundle: Copy.bundle)
                    : BackupHelp.keysUnreadable)
                    .rowMark(.sheet)
            }
            .foregroundStyle(Theme.ink)
            .disabled(!model.keysReadable)
            .accessibilityIdentifier("backup.make")
            Button { picking = true } label: {
                // The file picker comes up as a sheet.
                DashLabel(String(localized: "Restore from a backup", bundle: Copy.bundle)).rowMark(.sheet)
            }
            .foregroundStyle(Theme.ink)
            .disabled(!model.keysReadable)
            .accessibilityIdentifier("backup.restore")
        } header: {
            header(String(localized: "Backup", bundle: Copy.bundle), help: "backup.footer", info: "backup")
        }
        .paperRow()
    }

    private var help: some View {
        Section {
            helpText(Self.logHelp, id: "settings.logFooter")
            Button {
                withAnimation(PaperMotion.change(reduceMotion: reduceMotion)) { wakeShown.toggle() }
            } label: {
                DashLabel(WakeHelp.title)
            }
            .foregroundStyle(Theme.ink)
            .accessibilityValue(wakeShown ? "Shown" : "Hidden")
            .accessibilityIdentifier("settings.wake")
            if wakeShown {
                PaperHelp(text: WakeHelp.lines.joined(separator: "\n"), id: "settings.wakeHelp")
            }
            ShareLink(item: LogFile(), preview: SharePreview("Tether log")) {
                DashLabel(String(localized: "Share the log", bundle: Copy.bundle)).rowMark(.share)
            }
            .accessibilityIdentifier("settings.log")
            Button { showDiagnostics = true } label: {
                DashLabel(String(localized: "Diagnostics", bundle: Copy.bundle)).rowMark(.page)
            }
            .accessibilityIdentifier("settings.diagnostics")
            // Anonymous stats (#431): the switch, then the screen of what's sent.
            Toggle(isOn: Binding { model.statsOn } set: { model.setStatsOn($0) }) {
                DashLabel(Copy.statsSetting, note: Copy.statsSettingNote)
            }
            .toggleStyle(.ink)
            .accessibilityIdentifier("settings.stats")
            Button { showStats = true } label: {
                row(Copy.statsWhatsSent, value: model.statsLastSent)
            }
            // A row, not a link: the title in ink.
            .foregroundStyle(Theme.ink)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.statsScreen")
            Link(destination: URL(string: "https://github.com/viktor-svirsky/tether")!) {
                DashLabel(String(localized: "Help and source code", bundle: Copy.bundle)).rowMark(.link)
            }
            .accessibilityIdentifier("settings.help")
            Link(destination: URL(string: "https://discord.gg/c9DVf9bjSE")!) {
                DashLabel(String(localized: "Chat on Discord", bundle: Copy.bundle)).rowMark(.link)
            }
            .accessibilityIdentifier("settings.discord")
            Link(destination: URL(string: "https://github.com/viktor-svirsky/tether")!) {
                DashLabel(String(localized: "Star Tether on GitHub", bundle: Copy.bundle)).rowMark(.link)
            }
            .accessibilityIdentifier("settings.star")
        } header: {
            header(String(localized: "Help", bundle: Copy.bundle), help: "settings.logFooter", info: "help")
        }
        .paperRow()
    }

    static var logHelp: String { Copy.sentences(String(localized: "The log is a text file of what Tether did lately, for a bug report. Keys and full addresses are left out.", bundle: Copy.bundle), Copy.statsHelp) }

    @ViewBuilder private var about: some View {
        Section {
            row(String(localized: "Version", bundle: Copy.bundle), value: Model.version)
                .accessibilityIdentifier("settings.version")
            if let expiry = model.expiry {
                row(String(localized: "Stops opening", bundle: Copy.bundle), value: expiry.expires.formatted(date: .abbreviated, time: .omitted))
                    .accessibilityIdentifier("settings.expires")
            }
            row(String(localized: "License", bundle: Copy.bundle), value: "MIT")
        } header: {
            header(String(localized: "About", bundle: Copy.bundle))
        } footer: {
            // Not behind an (i): when the build stops opening is a status, not help.
            if let expiry = model.expiry {
                note(AppExpiry.about(created: expiry.created))
                    .accessibilityIdentifier("settings.expiresFooter")
            }
        }
        .paperRow()
    }
}

/// The system's notification center, for `NoticePoster`. Each notice shows at once. While Tether is
/// on screen it shows none: the screen says the same.
@MainActor
final class SystemNoticeCenter: NSObject, NoticeCenter, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private let log: @MainActor (String) -> Void

    init(log: @escaping @MainActor (String) -> Void) {
        self.log = log
        super.init()
        center.delegate = self
    }

    /// iOS asks this when it thinks Tether is in front. Right after Tether leaves the screen it still
    /// does, and with no answer it dropped a notice posted then (#235). Only an active app keeps it quiet.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await UIApplication.shared.applicationState == .active ? [] : [.banner, .list, .sound]
    }

    func permission() async -> NoticePermission {
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: .allowed // also provisional and ephemeral, which deliver
        }
    }

    func ask() async -> Bool {
        do {
            let allowed = try await center.requestAuthorization(options: [.alert, .sound])
            log("notifications \(allowed ? "allowed" : "refused")")
            return allowed
        } catch {
            log("notifications: asking failed: \(error)")
            return false
        }
    }

    func add(_ notice: Notice) async {
        await post(notice, trigger: nil)
    }

    func schedule(_ notice: Notice, after: TimeInterval) async {
        // A request with the same id replaces a waiting one, but not one that showed.
        center.removeDeliveredNotifications(withIdentifiers: [notice.id])
        await post(notice, trigger: UNTimeIntervalNotificationTrigger(timeInterval: after, repeats: false))
    }

    func remove(_ id: String) {
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }

    private func post(_ notice: Notice, trigger: UNNotificationTrigger?) async {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        do {
            try await center.add(UNNotificationRequest(identifier: notice.id, content: content, trigger: trigger))
        } catch {
            log("notification \(notice.kind.rawValue) not posted: \(error)")
        }
    }
}

/// A file picked for Restore, see `SettingsView.pickedFile`.
private struct PickedFile {
    let id = UUID()
    let url: URL
}

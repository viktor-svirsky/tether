import SwiftUI

struct MainView: View {
    @ObservedObject private var model = Model.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSize

    @State private var showSettings = false
    @State private var addingDevice = false
    /// The Wi-Fi offer being confirmed, see `WiFiConfirmSheet`.
    @State private var confirming: WiFiOffer?
    /// The device whose screen "How to set it" opens.
    @State private var howTo: WireGuardSetup.Peer?
    /// The total limit's lift being confirmed (#512).
    @State private var lifting: TotalLift?
    /// A device's screen or the proxy's is pushed on Home.
    @State private var pushedAway = false
    /// Set where a Duo's fold lies across Home, which then fills both panes.
    @State private var panes: FoldPanes?
    /// The notes past the first are showing, see `HomeNotesSection`. Here, so a fold keeps them open.
    @State private var notesExpanded = false
    /// The left column's width where Home has two, see `body`, or 0.
    @State private var leftColumn: CGFloat = 0
    /// The Settings button grows with the text size, so the dots stay inside its tap area.
    @ScaledMetric(relativeTo: .title3) private var settingsSize: CGFloat = 44

    /// A state change on this screen: the status, a warning that comes or goes, and a device or the
    /// proxy that comes, goes, connects or pauses. The list animates it, so rows and blocks fade in
    /// and out and the heights ease instead of jumping.
    private struct Change: Equatable {
        let status: HomeStatus
        let notes: [String]
        let others: [Bool]
        let devices: [Int]
        let proxy: Int?
        let wifi: [Bool]
    }

    private var change: Change {
        Change(status: model.homeStatus,
               notes: model.homeNotes.map(\.id),
               others: [model.notUsingTether.isEmpty, model.wireGuardReady != nil],
               devices: model.wireGuardPeers.map {
                   var hasher = Hasher()
                   hasher.combine($0.id)
                   hasher.combine(DeviceStatus($0, connected: model.wireGuardConnected, keptOut: model.blockedWithoutVPN, onlyFamily: model.vpnOnlyFamily, totalBlocked: model.totalBlocked).hashKey)
                   hasher.combine(model.limitStanding(of: $0.id).hashValue)
                   return hasher.finalize()
               },
               proxy: model.shownProxy.map { ProxyStatus($0, stats: model.proxyStats, hotspotOn: model.running, keptOut: model.blockedWithoutVPN, onlyFamily: model.vpnOnlyFamily, totalBlocked: model.totalBlocked).look.hashKey },
               wifi: [model.onWiFi, model.wifiOffer != nil, model.wifiStopped != nil])
    }

    /// Sharing, devices kept out or not: turning off the hotspot stops it either way.
    private var sharing: Bool {
        switch model.homeStatus {
        case .sharing, .keptOut: true
        // It shows with the hotspot off too.
        case .totalReached: model.sharing
        default: false
        }
    }

    /// A sheet or the intro covers Home, so its chart needn't move.
    private var covered: Bool { showSettings || addingDevice || confirming != nil || model.showsStats || model.showsLocalNetworkIntro }

    /// The note about a guest's end (#525) while Home is on screen with nothing over it, so VoiceOver
    /// can be told.
    private var guestNoteInSight: WireGuardSetup.GuestNote? {
        scenePhase == .active && !covered && !pushedAway ? model.guestNote : nil
    }

    /// A backup tapped in Files or Mail (#383), once the first launch's screen about Local Network is
    /// through: only its Continue closes that.
    private var backupWaiting: RestoreFile.ID? { model.showsLocalNetworkIntro ? nil : model.openedBackup?.id }

    /// Paper over one edge's safe area.
    private func paperStrip(_ edge: Edge, _ thickness: CGFloat) -> some View {
        let top = edge == .top
        return Theme.paper
            .frame(width: top ? nil : thickness, height: top ? thickness : nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: top ? .top : edge == .leading ? .leading : .trailing)
            .ignoresSafeArea(edges: Edge.Set(edge))
    }

    private func homeList(top: CGFloat = 4, @ViewBuilder content: () -> some View) -> some View {
        List(content: content)
            .paperList()
            // TETHER near the top, like the board, not a grouped list's gap down.
            .contentMargins(.top, top, for: .scrollContent)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: change)
    }

    @ViewBuilder
    private var statusSections: some View {
        // TETHER and the Settings button, outside any card.
        Section {
            HStack {
                Text("Tether")
                    .monoCaps()
                    // iOS 27 puts the capitals in a text's label too. Read as written.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Tether")
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("home.name")
                Spacer()
                Button { showSettings = true } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: settingsSize, height: settingsSize)
                        .contentShape(.rect)
                }
                // Plain, or a tap anywhere in the row opens Settings.
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("settings.open")
            }
            // In the same section, so no section gap opens between TETHER and the title.
            StatusCard(model: model, covered: covered, addDevice: { addingDevice = true },
                       shareWiFi: { confirming = model.wifiOffer }, askLift: { lifting = $0 }) { showSettings = true }
            WiFiAddressView(model: model) { howTo = $0 }
        }
        .paperRow()
        .listRowInsets(.vertical, 0)

        // The status card says what keeps the devices out. The rest is here, in one order.
        HomeNotesSection(model: model, expanded: $notesExpanded)
    }

    @ViewBuilder
    private var carrierSection: some View {
        // Only where the status card says Sharing, the same as measuring, see `HotspotSession.measureCarrier`.
        // On Wi-Fi nothing is measured.
        if model.homeStatus == .sharing, !model.onWiFi {
            CarrierSection(model: model)
        }
    }

    @ViewBuilder
    private func deviceSections(carrier: Bool = true) -> some View {
        if !model.wireGuardPeers.isEmpty || model.shownProxy != nil || !model.notUsingTether.isEmpty {
            Section {
                ForEach(model.wireGuardPeers) { peer in
                    let status = DeviceStatus(peer, connected: model.wireGuardConnected, keptOut: model.blockedWithoutVPN, onlyFamily: model.vpnOnlyFamily, totalBlocked: model.totalBlocked)
                    NavigationLink { DeviceView(model: model, peer: peer) } label: {
                        HomeDeviceRow(name: peer.name, status: status,
                                      state: status.label(now: model.clockNow, standing: model.limitStanding(of: peer.id)),
                                      used: Format.used(model.usage(of: peer.id).thisMonth.total, model.usagePeriod, limit: peer.limit),
                                      newConfig: model.newConfig(peer), guest: peer.guestUntil(now: model.clockNow))
                    }
                    .navigationLinkIndicatorVisibility(.hidden)
                    .accessibilityIdentifier("device.\(peer.name)")
                }
                if let proxy = model.shownProxy {
                    proxyRow(proxy)
                }
                // Opens Add a device, to set that device up (#109).
                if !model.notUsingTether.isEmpty {
                    Button { addingDevice = true } label: {
                        // Underlined, like the app's other links, since it opens a sheet.
                        Text(Format.notUsingTether(model.notUsingTether))
                            .font(.subheadline)
                            .underline()
                            .multilineTextAlignment(.leading)
                            .foregroundStyle(Theme.ink)
                    }
                    .accessibilityHint("Opens Add a device")
                    .accessibilityIdentifier("devices.notUsingTether")
                }
            } header: {
                Text("Devices")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .textCase(nil)
            }
            .paperRow()
        }

        // The stopped card has its own button. Without a code, the section says why.
        if model.wifiStopped == nil || model.wireGuardReady == nil {
            AddDeviceSection(model: model, first: model.wireGuardPeers.isEmpty && model.shownProxy == nil) { addingDevice = true }
                .paperRow()
        }

        // Where it waits for the hotspot and there's a Wi-Fi network too.
        if model.homeStatus == .waiting, model.wifiStopped == nil, model.wifiOffer != nil {
            WiFiOfferSection { confirming = model.wifiOffer }
        }

        if carrier { carrierSection }

        // At the foot of the screen, like the board: turning the hotspot off is the switch. Kept
        // out is sharing too. A sentence, not the board's mono capitals: it's an instruction (M11).
        if model.onWiFi {
            WiFiStopSection { model.stopWiFi() }
        } else if sharing {
            Section {
                Text(Copy.stopHint)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("status.stopHint")
            }
            .paperRow()
        }
    }

    var body: some View {
        NavigationStack {
            // A ZStack, not a Group: a Group would give each layout its own fold probe and copy of the
            // modifiers below.
            ZStack {
                if let panes {
                    // Folded like a laptop: the status stands up, the devices and controls lie flat.
                    VStack(spacing: panes.fold) {
                        homeList { statusSections }
                            .environment(\.shortPane, true)
                            .frame(height: panes.top)
                        homeList { deviceSections() }
                    }
                    .paperBackground(dots: false)
                } else if leftColumn > 0, verticalSize == .regular {
                    // Open in landscape: a column on each side of the fold, flat or folded like a book.
                    HStack(spacing: 0) {
                        // The carrier's numbers are about the sharing, so they sit under its graph.
                        homeList {
                            statusSections
                            carrierSection
                        }
                        .frame(width: leftColumn)
                        // Starts level with the status's title.
                        homeList(top: settingsSize + 44) { deviceSections(carrier: false) }
                    }
                    .paperBackground(dots: false)
                } else {
                    homeList {
                        statusSections
                        deviceSections()
                    }
                }
            }
            .onFoldPanes { panes = $0 }
            // The left column ends at the middle of the screen, where the fold is, not of the safe area.
            // Only the Duo's inner display is this wide without being compact in height.
            .onGeometryChange(for: CGFloat.self, of: { geometry in
                let insets = geometry.safeAreaInsets
                let width = geometry.size.width + insets.leading + insets.trailing
                let height = geometry.size.height + insets.top + insets.bottom
                return width > height && width >= 800 ? width / 2 - insets.leading : 0
            }) { leftColumn = $0 }
            // TETHER above is the screen's name, so the bar stays hidden. It's still set, because the
            // screens pushed from here use it for their back button.
            .navigationTitle("Tether")
            .toolbar(.hidden, for: .navigationBar)
            // Home has no navigation bar. Keep the paper behind the clock wherever iOS puts it: on top, or
            // on the Duo beside the page. An iPhone held sideways keeps its sides as they are.
            .overlay {
                GeometryReader { geometry in
                    let insets = geometry.safeAreaInsets
                    let sides = verticalSize == .regular
                    ZStack {
                        paperStrip(.top, insets.top)
                        paperStrip(.leading, sides ? insets.leading : 0)
                        paperStrip(.trailing, sides ? insets.trailing : 0)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            // On the list, not on the card's row, where a List can drop it.
            .alert(LimitRules.LiftQuestion(resets: "").title, isPresented: Binding(get: { lifting != nil }, set: { if !$0 { lifting = nil } }),
                   presenting: lifting) { lift in
                Button(LimitRules.LiftQuestion.confirm) { model.liftTotalLimit(lift.limit, in: lift.period) }
                Button("Cancel", role: .cancel) {}
            } message: { lift in
                Text(LimitRules.LiftQuestion(resets: lift.resets).message)
            }
            .sheet(isPresented: $showSettings) { SettingsView(model: model) }
            .sheet(isPresented: $addingDevice) { AddDeviceSheet(model: model) }
            .sheet(item: $confirming) { WiFiConfirmSheet(model: model, offer: $0) }
            .navigationDestination(item: $howTo) { DeviceView(model: model, peer: $0) }
            // Home's stats note: What's sent (#431).
            .sheet(isPresented: $model.showsStats) { StatsSheet(model: model) }
            // Only its Continue closes it, see `LocalNetworkIntro`.
            .fullScreenCover(isPresented: .constant(model.showsLocalNetworkIntro)) { LocalNetworkIntroView(model: model) }
            // Some demos open on a sheet, for the screenshots and the tests.
            .onAppear {
                if model.opensSettings { showSettings = true }
                if model.opensAddDevice { addingDevice = true }
            }
            // A backup tapped in Files or Mail opens Settings, whose Restore sheet takes it. Add a device
            // or What's sent closes first, and the sheet or the intro going has a moment to finish.
            .onOpenURL { model.openBackup($0) }
            .task(id: backupWaiting) {
                guard backupWaiting != nil, !showSettings else { return }
                addingDevice = false
                confirming = nil
                model.showsStats = false
                try? await Task.sleep(for: .milliseconds(600))
                if !Task.isCancelled { showSettings = true }
            }
            .onChange(of: covered, initial: true) {
                model.home(covered: covered, active: scenePhase == .active)
                model.homeInFront(!covered && !pushedAway)
            }
            // Pushing a screen takes Home away, and going back brings it again. The carrier is measured
            // only while Home is in front, see `HotspotSession.homeInFront`. Told here directly, not
            // through a change this view, as it goes, may never see.
            .onAppear {
                pushedAway = false
                model.homeInFront(!covered)
            }
            .onDisappear {
                pushedAway = true
                model.homeInFront(false)
            }
            .onChange(of: scenePhase, initial: true) { model.home(covered: covered, active: scenePhase == .active) }
            // Not at once: a screen or sheet that just went has VoiceOver read what's under it first.
            .task(id: guestNoteInSight) {
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { model.announceGuestNote() }
            }
        }
    }

}

extension MainView {
    /// The proxy's row under the devices (#78), once it's on: like a device's, with how many
    /// connections are open in place of Connected.
    private func proxyRow(_ proxy: WireGuardSetup.Proxy) -> some View {
        let status = ProxyStatus(proxy, stats: model.proxyStats, hotspotOn: model.running, keptOut: model.blockedWithoutVPN, onlyFamily: model.vpnOnlyFamily, totalBlocked: model.totalBlocked)
        return NavigationLink { ProxyView(model: model) } label: {
            HomeDeviceRow(name: ProxyStatus.title, status: status.look, state: status.label(now: model.clockNow),
                          used: Format.used(model.usage(of: proxy.id).thisMonth.total, model.usagePeriod, limit: proxy.limit))
        }
        .navigationLinkIndicatorVisibility(.hidden)
        .accessibilityIdentifier("proxy.row")
    }
}

private extension DeviceStatus {
    /// Which state, without a pause's end: a new end isn't a change the list animates.
    var hashKey: Int {
        switch self {
        case .connected: 0
        case .notConnected: 1
        case .paused: 2
        case .keptOut: 3
        case .totalBlocked: 4
        }
    }
}

/// A device on Home, like the board: a dash and the name, what it used on the right, and its state
/// in words under it, after the live dot when it's connected, and at the end the mark that it opens a
/// screen. One that isn't connected is drawn in the secondary colour. Where the two don't fit on one line, as "3.12 GB of 10 GB this month" with a
/// long name, and always at the accessibility text sizes, the use goes under the name, or the name
/// would break inside words.
struct HomeDeviceRow: View {
    let name: String
    let status: DeviceStatus
    /// The state in words, like Connected or Paused until 18:00.
    let state: String
    let used: String
    var newConfig: HotspotSession.NewConfig? = nil
    /// Until when a guest stays (#525), under the state, which stays as it is.
    var guest: String? = nil
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        HStack(spacing: 10) {
            lines.frame(maxWidth: .infinity, alignment: .leading)
            // It opens the device's screen, where its problems are fixed. The system's chevron is hidden:
            // its grey is the system's, not the paper's (#411).
            RowMarkView(mark: .page)
        }
        .frame(minHeight: 44)
    }

    private var lines: some View {
        VStack(alignment: .leading, spacing: 4) {
            if textSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        nameText.lineLimit(1)
                        Spacer(minLength: 8)
                        usedText.lineLimit(1)
                    }
                    stacked
                }
            }
            HStack(spacing: 6) {
                if status == .connected {
                    Circle().fill(Theme.live).frame(width: 6, height: 6).accessibilityHidden(true)
                }
                Text(state).fixedSize(horizontal: false, vertical: true)
            }
            .font(.subheadline)
            .foregroundStyle(Theme.secondary)
            if let guest {
                Text(guest)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // A step further down than the lines above, so it reads as its own line (#412).
            if let newConfig { OldAddressLabel(reason: newConfig).padding(.top, 4) }
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 4) {
            nameText
            usedText
        }
    }

    private var nameText: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            DashMark(space: true)
            Text(name).foregroundStyle(status == .connected ? Theme.ink : Theme.secondary)
        }
    }

    private var usedText: some View {
        Text(used)
            .font(.subheadline)
            .foregroundStyle(Theme.secondary)
            // A List row can settle on one line for it, cutting "this month" off at the large sizes (#405).
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Waiting for the hotspot's network doesn't distinguish off from on with no device joined.
/// On Home it also says Tether sleeps once it's left waiting (H2): Add a device is open while the
/// person is in Tether, so it doesn't.
struct HotspotWaitingHint: View {
    let id: String
    var sleeps = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Turn on Personal Hotspot, then join it from the other device. Tether starts when the first device joins.")
                .accessibilityIdentifier("\(id).hotspotHint")
            HotspotSettingsLink()
                .accessibilityIdentifier("\(id).hotspotPath")
            // After the path, so the link stays under the sentence it's for.
            if sleeps {
                Text(HomeStatus.sleepHint)
                    .padding(.top, 8)
                    .accessibilityIdentifier("\(id).sleepHint")
            }
        }
    }
}

/// Where Personal Hotspot is turned on, as a link to Settings.
struct HotspotSettingsLink: View {
    var body: some View {
        Button(action: StatusCard.openHotspotSettings) {
            Text(Copy.hotspotPath)
                .underline()
                .multilineTextAlignment(.leading)
                .foregroundStyle(Theme.ink)
                // A taller tap target: on one line, as on the iPhone Duo's wide display, the text is too short.
                // More below than above, where only 4 points separate it from the sentence.
                .padding(.top, 4)
                .padding(.bottom, 12)
                .contentShape(.rect)
        }
        // Plain, or a tap anywhere in the card or the row opens Settings.
        .buttonStyle(.plain)
        .accessibilityHint("Opens Settings")
        // Takes the padding back, so nothing around it moves.
        .padding(.top, -4)
        .padding(.bottom, -12)
    }
}

extension EnvironmentValues {
    /// Home's status above a laptop fold, drawn tighter so the whole card shows there.
    @Entry var shortPane = false
}

/// The last 30 seconds as one ink line for download, upload as faint dots every half second, and a red dot
/// at now on the download line. No grid and no axis: PEAK under it says what the top means.
///
/// Motion: each new sample draws the lines once, at their new place (`SpeedLine.Step`). They start
/// out shifted right by one second and scaled to the old peak, so they look as before, then ease
/// into place in 0.3 s and hold still until the next sample. Only that offset and scale animate, so
/// a frame of the move redraws no path. Under Reduce Motion or in Low Power Mode the line steps once
/// a second instead.
struct SpeedHistoryGraph: View {
    @ObservedObject var history: SpeedHistory
    /// A sheet covers Home: the line steps instead of moving, as nobody sees it.
    var covered = false
    var identifier = "traffic.history"
    /// Off while another screen is pushed over Home.
    @State private var onScreen = false
    private var samples: [SpeedSample] { history.samples }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    /// Grows a little with the text, capped, so the line keeps its shape at the largest sizes.
    @ScaledMetric(relativeTo: .caption) private var scaledHeight: CGFloat = 104
    @Environment(\.shortPane) private var shortPane
    private var height: CGFloat { min(scaledHeight, 160) * (shortPane ? 0.7 : 1) }

    /// What's drawn: the samples and their scale.
    @State private var frame = SpeedLine.Frame()
    /// Where the current move starts, see `SpeedLine.Step`.
    @State private var start = Move()
    /// One more per move: each change plays the move once.
    @State private var moves = 0

    struct Move {
        var slide: CGFloat = 0
        var stretch: CGFloat = 1
        var dotRise: CGFloat = 0
    }

    static let ease: TimeInterval = 0.3

    private var peakText: Text {
        Text(Format.speed(SpeedLine.peak(samples)))
    }

    private var footer: AnyLayout {
        textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
    }

    private var moving: Bool { Self.motionAllowed(reduceMotion: reduceMotion) && onScreen && !covered }

    /// Whether the speeds move between samples: not under Reduce Motion, nor in Low Power Mode,
    /// read at each sample, so turning it on stops the motion at the next second.
    static func motionAllowed(reduceMotion: Bool) -> Bool {
        !reduceMotion && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    var body: some View {
        VStack(spacing: 14) {
            GeometryReader { geometry in
                plot(geometry.size)
            }
            .frame(height: height)
            // Side by side, or one under the other at the accessibility sizes, where the peak would break.
            footer {
                if textSize.isAccessibilitySize {
                    // Its own line, which shrinks a little rather than break: "PEAK 3.2 / MBIT/S" read
                    // as two values, and "123.4 MBIT/S" doesn't fit a line at the largest size (#406).
                    Text("Peak")
                    peakText.lineLimit(1).minimumScaleFactor(0.6)
                } else {
                    Text("Peak \(peakText)")
                    Spacer(minLength: 8)
                }
                Text("30 s")
            }
            .contentTransition(.numericText())
            .animation(moving ? .easeOut(duration: Self.ease) : nil, value: SpeedLine.peak(samples))
            // Without monoCaps' spacing at the accessibility sizes, so less has to shrink. Before
            // monoCaps: the innermost tracking wins.
            .tracking(textSize.isAccessibilitySize ? 0 : Copy.letterSpacing(2))
            .monoCaps()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The whole graph, drawn or not: with no samples yet VoiceOver would frame only the footer,
        // too small a target for the audit.
        .contentShape(.accessibility, Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speed history, last 30 seconds")
        .accessibilityValue(samples.isEmpty ? "Waiting for traffic samples" :
            "Peak download \(Format.speed(samples.map(\.down).max() ?? 0)), peak upload \(Format.speed(samples.map(\.up).max() ?? 0))")
        .accessibilityIdentifier(identifier)
        .onAppear {
            onScreen = true
            frame = SpeedLine.Step(from: nil, to: samples).frame
        }
        .onDisappear { onScreen = false }
        .onChange(of: samples) { _, new in advance(to: new) }
    }

    private func advance(to samples: [SpeedSample]) {
        let step = SpeedLine.Step(from: frame, to: samples)
        frame = step.frame
        guard moving, step.slide > 0 || step.stretch != 1 || step.dotRise != 0 else { return }
        start = Move(slide: step.slide, stretch: step.stretch, dotRise: step.dotRise)
        moves &+= 1
    }

    private func plot(_ size: CGSize) -> some View {
        let down = SpeedLine.line(SpeedLine.points(frame.shown, \.down, top: frame.top, size: size), size: size)
        let up = SpeedLine.dots(frame.shown, \.up, top: frame.top, size: size)
        let start = start
        return ZStack(alignment: .topLeading) {
            ZStack {
                Path { path in
                    for dot in up { path.addEllipse(in: CGRect(x: dot.x - 0.8, y: dot.y - 0.8, width: 1.6, height: 1.6)) }
                }
                .fill(Theme.secondary)
                Path(SpeedLine.path(through: down))
                    .stroke(Theme.ink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
            .keyframeAnimator(initialValue: Move(), trigger: moves) { content, move in
                content
                    .scaleEffect(x: 1, y: move.stretch, anchor: .bottom)
                    .offset(x: move.slide * size.width)
            } keyframes: { _ in
                KeyframeTrack(\.slide) {
                    MoveKeyframe(start.slide)
                    LinearKeyframe(0, duration: Self.ease, timingCurve: .easeOut)
                }
                KeyframeTrack(\.stretch) {
                    MoveKeyframe(start.stretch)
                    LinearKeyframe(1, duration: Self.ease, timingCurve: .easeOut)
                }
            }
            .frame(width: size.width, height: size.height)
            // Cut at the left and right edges, with room for the stroke at the bottom.
            .mask(Rectangle().padding(.vertical, -2))
            // Outside the cut and the scale, so it stays round at the right edge, easing up or down.
            if let now = down.last {
                LiveDot()
                    .keyframeAnimator(initialValue: CGFloat(0), trigger: moves) { content, rise in
                        content.offset(y: -rise * size.height)
                    } keyframes: { _ in
                        MoveKeyframe(start.dotRise)
                        LinearKeyframe(0, duration: Self.ease, timingCurve: .easeOut)
                    }
                    .position(now)
            }
        }
    }
}

/// The red dot at now: a solid dot in a faint ring.
private struct LiveDot: View {
    var body: some View {
        ZStack {
            Circle().fill(Theme.live.opacity(0.16)).frame(width: 18, height: 18)
            Circle().fill(Theme.live).frame(width: 8, height: 8)
        }
    }
}

/// How fast data moves right now, down in ink and up in the secondary colour, the numbers rolling
/// to each new value. At the accessibility text sizes the two don't fit side by side, and each
/// would break over three lines, so they stack (#176).
struct SpeedRow: View {
    let down: Double
    let up: Double
    /// Home's, or a device's on its screen (#402).
    var identifier = "traffic"
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var layout: AnyLayout {
        textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
    }

    var body: some View {
        layout {
            speed("arrow.down", down)
                .foregroundStyle(Theme.ink)
                .accessibilityLabel("Download \(Format.speed(down))")
                .accessibilityIdentifier("\(identifier).download")
            speed("arrow.up", up)
                .foregroundStyle(Theme.secondary)
                .accessibilityLabel("Upload \(Format.speed(up))")
                .accessibilityIdentifier("\(identifier).upload")
        }
        .animation(SpeedHistoryGraph.motionAllowed(reduceMotion: reduceMotion) ? .snappy(duration: 0.3) : nil, value: [down, up])
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(identifier).speeds")
    }

    /// "↓ 3.2" big, with "Mbit/s" small and secondary after it.
    private func speed(_ symbol: String, _ bps: Double) -> some View {
        let speed = Format.speedParts(bps)
        let number = speed.number, unit = " " + speed.unit
        return Text("\(Text(Image(systemName: symbol)).font(.title2)) \(number)\(Text(unit).font(.subheadline.weight(.regular)).foregroundStyle(Theme.secondary))")
            .font(.title.weight(.medium).monospacedDigit())
            .contentTransition(.numericText(value: bps))
            // One line each, the unit too: at the largest text sizes "400 kbit/s" would break.
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .frame(maxWidth: textSize.isAccessibilitySize ? nil : .infinity, alignment: .leading)
    }
}

/// The one-second answer at the top of Home: a big light title saying whether this phone shares,
/// with the live dot while it does, who uses it, and under that the speeds while sharing, or what's
/// wrong and what to do (`HomeStatus`). Turning off Personal Hotspot is how sharing stops, so
/// there's no switch.
struct StatusCard: View {
    @ObservedObject var model: Model
    /// A sheet covers Home, see `SpeedHistoryGraph.covered`.
    var covered = false
    /// The stopped card's buttons, see `WiFiStoppedView`.
    var addDevice: () -> Void = {}
    var shareWiFi: () -> Void = {}
    /// The total limit's Lift button (#512), which asks first.
    var askLift: (TotalLift) -> Void = { _ in }
    /// Opens Tether's Settings sheet, the way to Only share through a VPN while it keeps the devices out.
    var openSettings: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The board's 52 points, growing with the text and capped so a long title still fits a few lines.
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize: CGFloat = 52

    @Environment(\.shortPane) private var shortPane
    private var status: HomeStatus { model.homeStatus }

    /// Opens Settings at its main screen, where Personal Hotspot is near the top. Nothing goes
    /// straight to the Personal Hotspot page any more: on iOS 27, App-prefs:INTERNET_TETHERING and
    /// every App-prefs spelling of it open Settings > Apps, and iOS refuses prefs:root= links from apps.
    static func openHotspotSettings() {
        UIApplication.shared.open(URL(string: "App-prefs:")!)
    }

    /// The line under the title: who uses Tether while sharing, the state's own line otherwise.
    private var headline: String? {
        guard status == .sharing else { return status.line }
        let proxy = model.shownProxy.map { ProxyStatus($0, stats: model.proxyStats, hotspotOn: model.running, keptOut: model.blockedWithoutVPN, onlyFamily: model.vpnOnlyFamily).inUse } ?? false
        return UsingTether.headline(devices: model.wireGuardConnected.count, proxy: proxy,
                                    paused: model.wireGuardPeers.filter { $0.paused != nil }.count,
                                    added: !model.wireGuardPeers.isEmpty || model.shownProxy != nil, wiFi: model.onWiFi)
    }

    /// A WireGuard problem's line keeps the identifier its text had under the card before (M9).
    private var headlineID: String {
        if case .problem = status { return "wireguard.problem" }
        return "status.headline"
    }

    /// Whether anything shows under the line: a problem without a button has only its two lines.
    private var hasBody: Bool {
        if case let .problem(problem) = status { return problem.action != nil }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(status.title)
                    .font(.system(size: min(titleSize, 80), weight: .light))
                    .tracking(Copy.letterSpacing(-1))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(Copy.titleLines(status.title))
                    .minimumScaleFactor(0.4)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .accessibilityIdentifier("status.title")
                if status.live {
                    Circle()
                        .fill(Theme.live)
                        .frame(width: 10, height: 10)
                        .transition(.opacity)
                        .accessibilityHidden(true)
                }
            }
            if let headline {
                Text(headline)
                    .font(.callout)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .padding(.top, 10)
                    .accessibilityIdentifier(headlineID)
                    .transition(.opacity)
            }
            Group {
                switch status {
                case .localNetworkOff:
                    VStack(alignment: .leading, spacing: 12) {
                        // Its text and its button: two views, so this stack spaces them.
                        LocalNetworkWarning(id: "localNetwork")
                    }
                case .sharing:
                    VStack(alignment: .leading, spacing: 14) {
                        SpeedRow(down: model.downSpeed, up: model.upSpeed)
                        SpeedHistoryGraph(history: model.speedHistory, covered: covered)
                    }
                    .liveCard()
                case .keptOut:
                    keptOut
                case let .totalReached(resets, _):
                    totalReached(resets: resets)
                case .waiting:
                    if let why = model.wifiStopped {
                        WiFiStoppedView(model: model, why: why, add: addDevice, share: shareWiFi)
                    } else {
                        HotspotWaitingHint(id: "status", sleeps: true)
                            .font(.callout)
                            .foregroundStyle(Theme.ink)
                    }
                case let .problem(problem):
                    if let action = problem.action {
                        WireGuardProblemAction(model: model, action: action)
                    }
                }
            }
            .padding(.top, hasBody ? (shortPane ? 16 : 28) : 0)
            .transition(.opacity)
        }
        .padding(.top, shortPane ? 8 : 36)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: headline)
    }

    /// The total limit is reached (#512): the way to lift it, and that there's no VPN either.
    private func totalReached(resets: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let vpn = status.body {
                Text(vpn)
                    .font(.callout)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("status.totalVPN")
            }
            Button(LimitRules.LiftQuestion.confirm) {
                if let limit = model.totalLimit { askLift(TotalLift(limit: limit, period: model.totalPeriod, resets: resets)) }
            }
            .buttonStyle(InkCapsuleButtonStyle(outlined: true))
            .accessibilityIdentifier("status.lift")
        }
    }

    /// Only share through a VPN keeps every device out (H1): what to do, and the way to the switch.
    /// No button that turns the rule off here: one wrong tap would send traffic outside the VPN.
    private var keptOut: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(status.body ?? "")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("vpn.blocked")
            Button(action: openSettings) {
                Text(Copy.openTetherSettings)
                    .underline()
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
            }
            // Plain, or a tap anywhere in the card opens Settings.
            .buttonStyle(.plain)
            .accessibilityHint("Opens Tether's Settings")
            .accessibilityIdentifier("status.openSettings")
        }
        .font(.callout)
        .foregroundStyle(Theme.ink)
    }
}

/// What the lift's confirmation shows, and lifts: nothing once the limit or the count has changed.
struct TotalLift {
    let limit: UInt64
    let period: DateInterval
    let resets: String
}

#Preview("Main screen") {
    MainView()
}

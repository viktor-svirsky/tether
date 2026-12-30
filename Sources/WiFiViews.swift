import SwiftUI

/// The offer is confirmed for what was seen then, see `WiFiOffer`, so each one is its own sheet.
extension WiFiOffer: Identifiable {
    var id: Int { observation }
}

/// Under Add a device while the iPhone is on a Wi-Fi network and nothing shares: the way to share there.
struct WiFiOfferSection: View {
    let share: () -> Void

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("Or share over Wi-Fi")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("wifi.offer.title")
                Text("For devices on the Wi-Fi this iPhone is on. The Wi-Fi network doesn't need its own internet.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wifi.offer.detail")
                Button("Share over Wi-Fi", action: share)
                    .buttonStyle(InkCapsuleButtonStyle(outlined: true))
                    .padding(.top, 4)
                    .accessibilityIdentifier("wifi.share")
            }
        }
        .paperRow()
    }
}

/// "Share over the Wi-Fi you're on?", for one offer. It goes when the offer changes or goes, so what's
/// confirmed is what was read.
struct WiFiConfirmSheet: View {
    @ObservedObject var model: Model
    let offer: WiFiOffer
    @Environment(\.dismiss) private var dismiss
    @AppStorage private var useCellular: Bool

    init(model: Model, offer: WiFiOffer) {
        self.model = model
        self.offer = offer
        _useCellular = AppStorage(wrappedValue: false, HotspotSession.useCellularKey, store: model.settingsDefaults)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Share over the Wi-Fi you're on?")
                        .font(.system(.largeTitle, weight: .light))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("wifi.confirm.title")
                    // Under Only share through a VPN the switch changes nothing.
                    Text(CellularText.devices(model.wireGuardPeers.count, cellularOnly: useCellular && !model.onlyThroughVPN))
                        .accessibilityIdentifier("wifi.confirm.devices")
                    Text("Others on it may see this iPhone. Only devices with your WireGuard codes get through. Share on a network you trust.")
                        .accessibilityIdentifier("wifi.confirm.others")
                    if model.onlyThroughVPN {
                        Text("If a VPN on this iPhone drops, your devices' traffic may go out unprotected.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .liveCard()
                            .accessibilityIdentifier("wifi.confirm.vpn")
                    }
                    CellularSwitch(model: model)
                    Text("Stops if this iPhone leaves the Wi-Fi or its address changes.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondary)
                        .accessibilityIdentifier("wifi.confirm.stops")
                }
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 8)
            }
            .paperBackground()
            .safeAreaInset(edge: .bottom) {
                // Refused when the network changed since the offer: then the sheet goes by `onChange`
                // below, and Home shows what there is, not Sharing.
                Button { if model.approveWiFi(offer) { dismiss() } } label: {
                    Text("Start sharing").frame(maxWidth: .infinity)
                }
                .buttonStyle(InkCapsuleButtonStyle())
                .padding(.horizontal, 24)
                .padding(.vertical, 8)
                .background(Theme.paper)
                .accessibilityIdentifier("wifi.start")
            }
            .paperViewport()
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                        .accessibilityIdentifier("wifi.confirm.close")
                }
            }
            .paperBar()
        }
        .tint(Theme.ink)
        .onChange(of: model.wifiOffer, initial: true) { _, now in
            if now != offer { dismiss() }
        }
    }
}

/// The cellular data switch (#507), in the confirmation and on the Wi-Fi card. It counts at once.
private struct CellularSwitch: View {
    let model: Model
    /// Where the devices' traffic goes, on the card while sharing, see `CellularText.state`.
    var state: String?
    @AppStorage private var on: Bool

    init(model: Model, state: String? = nil) {
        self.model = model
        self.state = state
        _on = AppStorage(wrappedValue: false, HotspotSession.useCellularKey, store: model.settingsDefaults)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: $on) { DashLabel(Copy.useCellularSetting) }
                .toggleStyle(.ink)
                .onChange(of: on) { model.checkCellular() }
                .accessibilityIdentifier("wifi.cellular")
            if let state {
                Text(state)
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                    .padding(.bottom, 4)
                    .accessibilityIdentifier("wifi.cellular.state")
            }
            Text(CellularText.help)
                .font(.subheadline)
                .foregroundStyle(Theme.secondary)
                .accessibilityIdentifier("wifi.cellular.help")
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// What VoiceOver gets for the address: what it is, then the address alone, without the isolate marks
/// and the break `AddressText` adds, which it would trip on.
private struct SpokenAddress: ViewModifier {
    let endpoint: String

    func body(content: Content) -> some View {
        content
            .accessibilityLabel("This iPhone's address")
            .accessibilityValue(endpoint)
    }
}

/// Under the status card while sharing over Wi-Fi: what goes in Endpoint, and for a device added
/// before, the way to its screen, which says how to change it there.
struct WiFiAddressView: View {
    @ObservedObject var model: Model
    let show: (WireGuardSetup.Peer) -> Void

    var body: some View {
        if let address = model.wifiEndpoint {
            let name = model.wifiNameEndpoint
            let endpoint = name ?? address
            VStack(alignment: .leading, spacing: 4) {
                if model.internetOverWiFi {
                    Text("Internet is going out over this Wi-Fi, not cellular.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("wifi.internet")
                }
                Text("This iPhone's address")
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                    .accessibilityHidden(true) // the address's own label
                AddressText(Copy.ltr(endpoint))
                    .font(.title3.weight(.semibold).monospaced())
                    .foregroundStyle(Theme.ink)
                    .modifier(SpokenAddress(endpoint: endpoint))
                    .accessibilityIdentifier("wifi.address")
                if name != nil {
                    Text("If a device can't find that name, use \(Copy.ltr(address)) instead.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wifi.fallback")
                }
                // One on the name needs nothing while it's answered.
                if model.wireGuardPeers.contains(where: { name == nil || !model.usesName($0) }) {
                    Text("Added a device before? Its Endpoint in WireGuard must match this.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                        .accessibilityIdentifier("wifi.addedBefore")
                    howTo
                }
                CellularSwitch(model: model, state: CellularText.state(model.cellularUse, keptOut: model.blockedWithoutVPN || model.totalBlocked))
                    .foregroundStyle(Theme.ink)
                    .padding(.top, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
        }
    }

    /// One device opens its screen, more ask which one.
    @ViewBuilder private var howTo: some View {
        let peers = model.wireGuardPeers
        let label = Text("How to set it")
            .font(.subheadline)
            .underline()
            .foregroundStyle(Theme.ink)
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(.rect)
        Group {
            if peers.count == 1 {
                Button { show(peers[0]) } label: { label }
            } else {
                Menu {
                    ForEach(peers) { peer in
                        Button(peer.name) { show(peer) }
                    }
                } label: { label }
            }
        }
        // Plain, or a tap anywhere in the row would open it.
        .buttonStyle(.plain)
        .accessibilityIdentifier("wifi.howTo")
    }
}

/// The foot of Home while sharing over Wi-Fi: there's no hotspot to turn off, so a button stops it.
struct WiFiStopSection: View {
    let stop: () -> Void

    var body: some View {
        Section {
            VStack(spacing: 10) {
                Button("Stop sharing", action: stop)
                    .buttonStyle(InkCapsuleButtonStyle(outlined: true))
                    .accessibilityIdentifier("wifi.stop")
                Text("Can't connect? Some public Wi-Fi keeps devices apart. Use the hotspot there.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("wifi.cantConnect")
            }
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(.vertical, 0)
    }
}

/// In the waiting hint's place after Wi-Fi sharing ended by itself: what happened, and the ways on.
/// Each button is its own view, so the taps don't mix in the status card's row.
struct WiFiStoppedView: View {
    @ObservedObject var model: Model
    let why: WiFiEnd
    let add: () -> Void
    let share: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("wifi.stopped.title")
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondary)
                    .accessibilityIdentifier("wifi.stopped.detail")
                Button { model.dismissWiFiEnded() } label: {
                    Text(Copy.gotIt)
                        .font(.subheadline)
                        .underline()
                        .foregroundStyle(Theme.ink)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.bottom, -10) // its tap height would leave a gap under the card's last line
                .accessibilityIdentifier("wifi.stopped.gotIt")
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .liveCard()
            if why == .addressChanged {
                // The way back first: the devices only need the new address.
                shareButton(outlined: false)
                next
                addButton(outlined: true)
            } else {
                next
                addButton(outlined: false)
                shareButton(outlined: true)
            }
        }
    }

    private var title: String {
        why == .addressChanged ? String(localized: "This iPhone's Wi-Fi address changed", bundle: Copy.bundle)
                               : String(localized: "Wi-Fi sharing stopped", bundle: Copy.bundle)
    }

    private var detail: String {
        switch why {
        case .addressChanged: String(localized: "Sharing stopped. Tap Share over Wi-Fi. Then, on each device set to the old address, change Endpoint in WireGuard to the new one shown. No need to add them again.", bundle: Copy.bundle)
        case .interrupted: String(localized: "Tether couldn't watch the network for a while, during a phone call, for example. Your devices are disconnected.", bundle: Copy.bundle)
        // `.hotspot` shows no card, see `Model.wifiStopped`.
        case .networkChanged, .hotspot: String(localized: "This iPhone left the Wi-Fi or joined another. Your devices are disconnected.", bundle: Copy.bundle)
        }
    }

    private var next: some View {
        let endpoint = Copy.ltr(model.usualHotspotEndpoint)
        return Text(why == .addressChanged
                    ? "Or turn on Personal Hotspot and join it from the other device. If a device's Endpoint has a Wi-Fi address, put back what it was on the hotspot (usually \(endpoint))."
                    : "For the hotspot, turn it on and join it from the other device. Any device set to the Wi-Fi address needs its Endpoint in WireGuard put back to what it was on the hotspot (usually \(endpoint)).")
            .font(.subheadline)
            .foregroundStyle(Theme.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("wifi.stopped.hotspot")
    }

    @ViewBuilder private func addButton(outlined: Bool) -> some View {
        // Without a code there's no adding, and the section below says why.
        if model.wireGuardReady != nil {
            Button(action: add) {
                HStack(spacing: 8) {
                    Image(systemName: "plus").fontWeight(.bold).accessibilityHidden(true)
                    Text("Add a device")
                }
            }
            .buttonStyle(InkCapsuleButtonStyle(outlined: outlined))
            .accessibilityIdentifier("add.open")
        }
    }

    @ViewBuilder private func shareButton(outlined: Bool) -> some View {
        if model.wifiOffer != nil {
            Button("Share over Wi-Fi", action: share)
                .buttonStyle(InkCapsuleButtonStyle(outlined: outlined))
                .accessibilityIdentifier("wifi.share")
        }
    }
}

/// On a device's screen while sharing over Wi-Fi: what to change in its WireGuard, and what to put
/// back for the hotspot.
struct WiFiDeviceSection: View {
    @ObservedObject var model: Model
    let peer: WireGuardSetup.Peer
    @Binding var copied: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let address = model.wifiEndpoint {
            let name = model.wifiNameEndpoint
            let endpoint = name ?? address
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Use this \(peer.name) over Wi-Fi")
                        .font(.headline)
                        .foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("device.wifi.title")
                    if name != nil, model.usesName(peer) {
                        Text("Its Endpoint uses this iPhone's name, so it works on Wi-Fi and on the hotspot with no change. If it can't connect, use \(Copy.ltr(address)) instead.")
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondary)
                            .accessibilityIdentifier("device.wifi.how")
                    } else {
                        Text("In WireGuard on the \(peer.name), edit the tunnel and replace Endpoint with this iPhone's address:")
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondary)
                            .accessibilityIdentifier("device.wifi.how")
                        AddressText(Copy.ltr(endpoint))
                            .font(.title3.weight(.semibold).monospaced())
                            .foregroundStyle(Theme.ink)
                            .modifier(SpokenAddress(endpoint: endpoint))
                            .accessibilityIdentifier("device.wifi.address")
                        Button {
                            UIPasteboard.general.string = endpoint
                            withAnimation(PaperMotion.change(reduceMotion: reduceMotion)) { copied = Date() }
                        } label: {
                            InkOutline(title: String(localized: "Copy", bundle: Copy.bundle))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("device.wifi.copy")
                        back(address: address, named: name != nil)
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondary)
                            .accessibilityIdentifier("device.wifi.back")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .liveCard()
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }
            .paperRow()
        }
    }

    /// The name does for the hotspot too. Only the address has to be put back there.
    private func back(address: String, named: Bool) -> Text {
        let hotspot = Copy.ltr(model.hotspotEndpoint(of: peer))
        return named
            ? Text("If the \(peer.name) can't find that name, use \(Copy.ltr(address)) instead, and put back \(hotspot) for the hotspot.")
            : Text("For the hotspot again, put back \(hotspot).")
    }
}

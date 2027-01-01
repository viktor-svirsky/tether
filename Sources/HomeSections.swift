import SwiftUI

/// The way to add a device from the main screen: a button that opens `AddDeviceSheet`, the
/// prominent one while there's no device yet. When the next code couldn't be saved, it says so
/// instead, with the log to share, and there's no button: the devices that have a code still connect.
struct AddDeviceSection: View {
    @ObservedObject var model: Model
    let first: Bool
    let add: () -> Void

    var body: some View {
        if model.wireGuardReady != nil {
            Section {
                VStack(spacing: 10) {
                    addButton
                    if first {
                        Text("An iPad, a laptop or a travel router. It takes a minute.")
                            .font(.subheadline)
                            .foregroundStyle(Theme.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 20)
                            .accessibilityIdentifier("add.hint")
                    }
                }
            }
            .listRowBackground(Color.clear)
            // The rows' own side margins, so the button lines up with the card and the devices (#414).
            .listRowInsets(.vertical, 0)
        } else if let problem = model.wireGuardReadyProblem {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    WarningLabel(String(localized: "\(problem) If this stays, share the log.", bundle: Copy.bundle))
                        .accessibilityIdentifier("add.problem")
                    // Right here, as on the WireGuard problem's card, not in Settings (#408).
                    ShareLogLinks(id: "add")
                }
            } header: {
                // Like Devices above it: the system's grey header read as a button that's off (#408).
                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .textCase(nil)
            }
        }
    }

    private var title: String { first ? String(localized: "Add a device", bundle: Copy.bundle) : String(localized: "Add another device", bundle: Copy.bundle) }

    private var addButton: some View {
        // The icon and the title side by side: a Label in a list row can drop its icon.
        Button(action: add) {
            HStack(spacing: 8) {
                Image(systemName: "plus").fontWeight(.bold).accessibilityHidden(true)
                Text(title)
            }
        }
        .buttonStyle(InkCapsuleButtonStyle())
        .accessibilityIdentifier("add.open")
    }
}

/// This iPhone's link to the internet while sharing (#378): the data line's network and ping, jitter
/// and loss to the devices' DNS server, in a device's link's words, measured when Tether comes on
/// screen and on Measure again, see `HotspotSession.measureCarrier`.
struct CarrierSection: View {
    @ObservedObject var model: Model

    var body: some View {
        let carrier = model.carrierQuality
        Section {
            ForEach(carrier.rows, id: \.id) { row in
                LabeledContent { Text(row.value).foregroundStyle(Theme.secondary) } label: { DashLabel(row.label) }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("carrier.\(row.id)")
            }
            if !carrier.measuring {
                Button { model.measureCarrier() } label: {
                    Text(carrier.at == nil ? "Measure" : "Measure again").underline().foregroundStyle(Theme.ink)
                }
                .accessibilityIdentifier("carrier.measure")
            }
        } header: {
            PaperHeader(title: String(localized: "Carrier", bundle: Copy.bundle))
        } footer: {
            if let footer = carrier.footer() {
                Text(footer)
                    .foregroundStyle(Theme.secondary)
                    .accessibilityIdentifier("carrier.footer")
            }
        }
        .paperRow()
    }
}

/// The way out of a WireGuard problem, under its title and line on the status card (M9): start over
/// with new keys, after the same question as before, or share the log for a GitHub issue.
struct WireGuardProblemAction: View {
    @ObservedObject var model: Model
    let action: WireGuardProblem.Action
    @State private var confirmReset = false

    var body: some View {
        switch action {
        case .startOver:
            // Every device has to be added again, and an update may have read the keys (#174).
            Button(action.title) { confirmReset = true }
                .buttonStyle(InkCapsuleButtonStyle())
                .accessibilityIdentifier("wireguard.reset")
                .alert("Start over with new keys?", isPresented: $confirmReset) {
                    Button("Start Over", role: .destructive) { model.resetWireGuard() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Every device has to be added again. If you went back to an older Tether, update it instead.")
                }
        case .shareLog:
            ShareLogLinks(id: "wireguard")
        }
    }
}

/// Share the log, and where to send it: a GitHub issue. `id` names them `<id>.shareLog` and `<id>.issues`.
struct ShareLogLinks: View {
    let id: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ShareLink(item: LogFile(), preview: SharePreview("Tether log")) {
                Text(WireGuardProblem.Action.shareLog.title)
            }
            .buttonStyle(InkCapsuleButtonStyle())
            .accessibilityIdentifier("\(id).shareLog")
            Link(destination: URL(string: "https://\(Copy.issuesLink)")!) {
                Text(Copy.issuesLink)
                    .font(.subheadline)
                    .underline()
                    .foregroundStyle(Theme.ink)
                    // 44 points tall, or the audit finds the link too small to tap.
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
            }
            // Plain, or a tap anywhere in the card opens GitHub.
            .buttonStyle(.plain)
            .accessibilityLabel(Copy.issuesLinkLabel)
            // Voice Control answers to the address on screen too.
            .accessibilityInputLabels([Copy.issuesLinkLabel, Copy.issuesLink])
            .accessibilityHint("Opens GitHub")
            .accessibilityIdentifier("\(id).issues")
        }
    }
}

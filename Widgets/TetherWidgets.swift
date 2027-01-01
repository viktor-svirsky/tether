import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct TetherWidgets: WidgetBundle {
    var body: some Widget {
        StatusWidget()
        TetherLiveActivity()
        TetherControl()
    }
}

// MARK: Home and Lock Screen

struct StatusEntry: TimelineEntry {
    let date: Date
    let state: WidgetState
}

/// One entry, from what the app wrote.
struct StatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> StatusEntry {
        StatusEntry(date: Date(), state: WidgetState(sharing: true, awake: true, connected: [WidgetState.Device(id: UUID(), name: "MacBook")], vpn: true))
    }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : StatusEntry(date: Date(), state: .load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        // The app asks for a new one when something changes. While Tether is awake the widget also
        // looks again by itself, rarely, in case iOS closed Tether, which nothing announces.
        let now = Date()
        let state = WidgetState.load(now: now)
        completion(Timeline(entries: [StatusEntry(date: now, state: state)],
                            policy: state.awake ? .after(now.addingTimeInterval(WidgetState.lookAgainAfter)) : .never))
    }
}

struct StatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TetherStatus", provider: StatusProvider()) { entry in
            StatusView(state: entry.state)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Tether")
        .description("Whether Tether is sharing, the connected devices, and Start or Stop.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryCircular])
    }
}

struct StatusView: View {
    let state: WidgetState
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 0) {
                    Image(systemName: icon)
                    // The proxy's devices can't be counted, and 0 would say nothing is connected.
                    if state.proxyOnly {
                        Image(systemName: "network").font(.headline).accessibilityLabel("The proxy is in use")
                    } else {
                        Text("\(state.connected.count)").font(.headline)
                    }
                }
            }
        case .accessoryRectangular:
            VStack(alignment: .leading) {
                // "No device connected" in some languages is wider than this widget.
                Label(state.title, systemImage: icon).font(.headline).minimumScaleFactor(0.7)
                Text(state.detail).font(.caption)
            }
        default:
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: icon)
                        .font(.title2)
                        .foregroundStyle(state.live ? .green : .secondary)
                    Text(state.title).font(.headline).minimumScaleFactor(0.7)
                    // The small one has room for one line: smaller, a long reason still fits it.
                    Text(state.detail).font(.caption).foregroundStyle(.secondary).minimumScaleFactor(0.7)
                    Spacer(minLength: 0)
                    Button(intent: SetSharingIntent(!state.awake, fromWidget: true)) {
                        Text(state.awake ? "Stop" : "Start").frame(maxWidth: .infinity)
                    }
                    .tint(state.awake ? .red : .green)
                }
                if family == .systemMedium {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(state.connected.prefix(4)) { Label($0.name, systemImage: "laptopcomputer").font(.caption).privacySensitive() }
                        if let note = state.deviceNote { Text(note).font(.caption).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var icon: String {
        if state.pausedAtTotal { return "pause.circle" }
        if state.sharing, state.blockedWithoutVPN { return "lock.shield" }
        return state.sharing ? "link.circle.fill" : "link.circle"
    }
}

// MARK: Control Center

struct TetherControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "TetherControl", provider: Provider()) { value in
            // On is awake, paused at the total limit or not: the toggle still starts and stops.
            ControlWidgetToggle("Tether", isOn: value.awake, action: SetSharingIntent()) { on in
                Label(on ? value.paused ? "Paused" : "On" : "Off",
                      systemImage: on ? value.paused ? "pause.circle.fill" : "link.circle.fill" : "link.circle")
            }
        }
        .displayName("Tether")
        .description("Start or stop Tether.")
    }

    struct Value {
        var awake: Bool
        var paused: Bool
    }

    struct Provider: ControlValueProvider {
        var previewValue: Value { Value(awake: false, paused: false) }
        func currentValue() async throws -> Value {
            let state = WidgetState.load()
            return Value(awake: state.awake, paused: state.pausedAtTotal)
        }
    }
}

// MARK: Live Activity

struct TetherLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TetherActivityAttributes.self) { context in
            HStack {
                Image(systemName: context.state.totalBlocked ? "pause.circle.fill" : context.state.blockedWithoutVPN ? "lock.shield" : "link.circle.fill")
                    .font(.title2)
                    .foregroundStyle(context.state.totalBlocked || context.state.blockedWithoutVPN ? .orange : tint(context.state))
                VStack(alignment: .leading) {
                    Text(context.isStale ? WidgetProblem.unknown.text : headline(context.state)).font(.headline)
                    if !context.isStale, !names(context.state).isEmpty {
                        Text(names(context.state)).font(.caption).foregroundStyle(.secondary).privacySensitive()
                    }
                }
                Spacer()
                if !context.isStale, context.state.vpn { Text("VPN").font(.caption.bold()) }
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("Tether", systemImage: context.state.totalBlocked ? "pause.circle.fill" : "link.circle.fill")
                        .foregroundStyle(context.state.totalBlocked ? .orange : tint(context.state))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if !context.isStale, context.state.vpn { Text("VPN").font(.caption.bold()) }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.isStale ? WidgetProblem.unknown.text : WidgetState.activityOneLine(headline(context.state), names(context.state)))
                        .font(.caption).privacySensitive()
                }
            } compactLeading: {
                mark(context.state)
            } compactTrailing: {
                // Not a count nobody has stood by since: Tether may be gone, see `activityFreshFor`.
                if !context.isStale, context.state.proxyInUse, context.state.count == 0 {
                    Image(systemName: "network").accessibilityLabel("The proxy is in use")
                } else {
                    Text(context.isStale ? "?" : "\(context.state.count)")
                }
            } minimal: {
                mark(context.state)
            }
        }
    }

    /// The Dynamic Island's small mark.
    private func mark(_ state: TetherActivityAttributes.ContentState) -> some View {
        Image(systemName: state.totalBlocked ? "pause.fill" : "link").foregroundStyle(state.totalBlocked ? .orange : tint(state))
    }

    /// Green only while something is connected, see `WidgetState.activityLive`.
    private func tint(_ state: TetherActivityAttributes.ContentState) -> Color {
        WidgetState.activityLive(sharing: state.sharing, count: state.count, proxyInUse: state.proxyInUse) ? .green : .secondary
    }

    private func headline(_ state: TetherActivityAttributes.ContentState) -> String {
        WidgetState.activityHeadline(sharing: state.sharing, count: state.count, blockedWithoutVPN: state.blockedWithoutVPN,
                                     totalBlocked: state.totalBlocked, problem: state.problem, proxyInUse: state.proxyInUse)
    }

    private func names(_ state: TetherActivityAttributes.ContentState) -> String {
        WidgetState.activityLine(sharing: state.sharing, count: state.count, names: state.connected,
                                 totalBlocked: state.totalBlocked, problem: state.problem, proxyInUse: state.proxyInUse,
                                 blockedWithoutVPN: state.blockedWithoutVPN)
    }
}

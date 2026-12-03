import SwiftUI

/// A connected device's speed on its screen, or the proxy's (#382): down, up and the peak of the last
/// 30 seconds on one line, and the main screen's graph of them under it. Only this watches the
/// history, see `DeviceSpeed`, so the rest of the screen isn't redrawn each second (#166).
struct DeviceSpeedSection: View {
    @ObservedObject var history: SpeedHistory
    let shown: Bool
    /// A sheet covers the screen: the line steps instead of moving, as on Home.
    var covered = false
    /// The graph's, and with ".download" and ".upload" the line's.
    let identifier: String

    var body: some View {
        if shown {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    DeviceSpeedLine(samples: history.samples, identifier: identifier)
                    SpeedHistoryGraph(history: history, covered: covered, showsFooter: false, identifier: identifier)
                }
                .padding(.vertical, 4)
            }
            .paperRow()
        }
    }
}

/// "↓ 12.4 Mbit/s  ↑ 800 kbit/s     PEAK 31.0 MBIT/S", the last reading's speeds and the graph's peak,
/// all zero until the second reading. One under the other at the accessibility text sizes, like
/// `SpeedRow` (#176), and smaller when a line doesn't fit.
private struct DeviceSpeedLine: View {
    let samples: [SpeedSample]
    let identifier: String
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var down: Double { samples.last?.down ?? 0 }
    private var up: Double { samples.last?.up ?? 0 }
    private var peak: Double { SpeedLine.peak(samples) }

    private var layout: AnyLayout {
        textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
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
            if !textSize.isAccessibilitySize { Spacer(minLength: 8) }
            Text("Peak \(Format.speed(peak))")
                .monoCaps()
                .contentTransition(.numericText(value: peak))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                // Not read out: the graph under it says both peaks, and iOS 27 would read the
                // capitals here letter by letter.
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(SpeedHistoryGraph.motionAllowed(reduceMotion: reduceMotion) ? .snappy(duration: 0.3) : nil, value: [down, up, peak])
        // Each read on its own, as on Home: one element for the three failed the audit's hit area check.
        .accessibilityElement(children: .contain)
    }

    private func speed(_ symbol: String, _ bps: Double) -> some View {
        Text("\(Image(systemName: symbol)) \(Format.speed(bps))")
            .font(.subheadline.weight(.medium).monospacedDigit())
            .contentTransition(.numericText(value: bps))
            .lineLimit(1)
            .minimumScaleFactor(0.5)
    }
}

extension View {
    /// The device's speed is read while its screen is open, see `DeviceSpeed`. On the screen, not on
    /// the graph's row: a list row goes when it's scrolled away.
    func watchesSpeed(_ speed: DeviceSpeed, of id: WireGuardSetup.Peer.ID) -> some View {
        onAppear { speed.watch(id) }
            .onDisappear { speed.stopWatching(id) }
    }
}

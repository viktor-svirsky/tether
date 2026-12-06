import SwiftUI

/// A connected device's speed on its screen, or the proxy's (#382): the main screen's card, its
/// down and up speed with the graph of the last 30 seconds under it, for that device alone (#402).
/// Only this watches the history, see `DeviceSpeed`, so the rest of the screen isn't redrawn each
/// second (#166).
struct DeviceSpeedSection: View {
    @ObservedObject var history: SpeedHistory
    let shown: Bool
    /// A sheet covers the screen: the line steps instead of moving, as on Home.
    var covered = false
    /// The graph's, and with ".download", ".upload" and ".speeds" the speeds'.
    let identifier: String

    var body: some View {
        if shown {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    SpeedRow(down: history.samples.last?.down ?? 0, up: history.samples.last?.up ?? 0, identifier: identifier)
                    SpeedHistoryGraph(history: history, covered: covered, identifier: identifier)
                }
                .liveCard()
            }
            .paperRow()
        }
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

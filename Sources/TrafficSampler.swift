import Combine
import Foundation

/// One on-screen reading. The graph keeps at most thirty seconds, without filling gaps with traffic.
struct SpeedSample: Equatable, Identifiable {
    static let historyDuration: TimeInterval = 30
    let at: Date
    let up: Double
    let down: Double
    var id: Date { at }
}

/// Only the graph observes these updates, including readings taken while traffic is idle.
@MainActor
final class SpeedHistory: ObservableObject {
    @Published private(set) var samples: [SpeedSample] = []

    func append(_ sample: SpeedSample) {
        let cutoff = sample.at.addingTimeInterval(-SpeedSample.historyDuration)
        samples = samples.filter { $0.at >= cutoff && $0.at < sample.at } + [sample]
    }

    func reset() {
        if !samples.isEmpty { samples = [] }
    }
}

/// The speeds from how far the server's totals moved since the last sample. `HotspotSession` samples
/// every second on screen and resets it when the time since the last sample means nothing (off
/// screen, a new hotspot), so the first speed back doesn't average the time away in.
struct TrafficSampler {
    private var last: (totals: TrafficTotals, at: Date)?

    /// Bits per second up and down since the last sample, or nil when there's nothing to compare
    /// with: the first sample, or one at the same instant as the last.
    mutating func sample(_ totals: TrafficTotals, at now: Date) -> (up: Double, down: Double)? {
        defer { last = (totals, now) }
        guard let last else { return nil }
        let seconds = now.timeIntervalSince(last.at)
        guard seconds > 0 else { return nil }
        return (Self.bps(totals.bytesUp, last.totals.bytesUp, seconds), Self.bps(totals.bytesDown, last.totals.bytesDown, seconds))
    }

    mutating func reset() {
        last = nil
    }

    /// The server's counters never go backwards. The guard is only a safety net.
    private static func bps(_ new: UInt64, _ old: UInt64, _ seconds: TimeInterval) -> Double {
        new >= old ? Double(new - old) * 8 / seconds : 0
    }
}

/// The speed graph on one device's screen (#382): that device's speeds over the last 30 seconds,
/// read with the main graph's, every second on screen. Only while its screen is open, and only while
/// it's connected: a device that isn't, or a screen that closed, starts from nothing again.
/// Not observed itself: only `history` publishes, and only the device's graph watches it (#166).
@MainActor
final class DeviceSpeed {
    let history = SpeedHistory()
    /// The device or proxy whose screen is open.
    private(set) var watched: WireGuardSetup.Peer.ID?
    /// Its screens open: the old one can go after a new one for the same device came.
    private var screens = 0
    private var sampler = TrafficSampler()

    /// Its screen opened. Another device's graph goes.
    func watch(_ id: WireGuardSetup.Peer.ID) {
        guard watched != id else { return screens += 1 }
        watched = id
        screens = 1
        reset()
    }

    /// Its screen closed. Only if it's still the one open: the old screen can go after the new one came.
    func stopWatching(_ id: WireGuardSetup.Peer.ID) {
        guard watched == id else { return }
        screens -= 1
        guard screens == 0 else { return }
        watched = nil
        reset()
    }

    /// Its counts at this second, nil while it isn't connected, which empties the graph.
    func read(_ traffic: TrafficTotals?, at now: Date) {
        guard watched != nil, let traffic else { return reset() }
        guard let speeds = sampler.sample(traffic, at: now) else { return }
        history.append(SpeedSample(at: now, up: speeds.up, down: speeds.down))
    }

    func reset() {
        sampler.reset()
        history.reset()
    }

#if DEBUG
    /// A demo's graph, read as if its screen had been open, with no screen open: the first of its
    /// screens to close empties it.
    func readAsIfOpen(_ id: WireGuardSetup.Peer.ID) {
        watched = id
        screens = 0
        reset()
    }
#endif
}

extension HotspotSession {
    /// The open screen's device's counts in a read, while it shows as connected: for a device, the
    /// way its screen says Connected, for the proxy while it's open to its devices. Nil otherwise.
    func watchedTraffic(_ snap: ServerSnapshot) -> TrafficTotals? {
        guard let id = deviceSpeed.watched else { return nil }
        if let proxy, proxy.id == id {
            let status = ProxyStatus(proxy, stats: proxyStats, hotspotOn: running, keptOut: blockedWithoutVPN, totalBlocked: totalBlocked)
            return proxy.on && status.letsThrough ? snap.proxy.traffic : nil
        }
        guard let peer = wireGuardPeers.first(where: { $0.id == id }),
              DeviceStatus(peer, connected: wireGuardConnected, keptOut: blockedWithoutVPN, totalBlocked: totalBlocked) == .connected else { return nil }
        return snap.peers[peer.address]?.traffic
    }
}

extension ProxyStatus {
    /// Its devices' traffic gets through, so its screen shows its speed (#382).
    var letsThrough: Bool {
        if case .open = state { true } else { false }
    }
}

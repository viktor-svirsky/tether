#if DEBUG
import Foundation

// Stand-ins for the WireGuard server, the config page and the keep-alive sound, with what a test or
// a demo sets. The unit tests (Tests/) and the demos (DemoMode.swift) share them, so a demo can only
// show what the real session publishes. Foundation only, and compiled out of Release builds.

/// The WireGuard server, with errors to order and the counters and handshakes a test sets. It keeps
/// the real one's contract (see `WireGuardServing`): `start` applies the devices too, and is left
/// stopped when they're refused.
@MainActor
final class FakeServer: WireGuardServing {
    struct Failure: Error, CustomStringConvertible {
        var description: String { "port in use" }
    }

    /// Like what the real server says about a list it refuses.
    struct Refused: Error, CustomStringConvertible {
        var description: String { "the device list repeats a key or address" }
    }

    private(set) var running = false
    /// Thrown by every start while set, before the devices are applied.
    var startError: Error?
    /// Every list with a device on this tunnel address is refused, by `setPeers` and so by `start`:
    /// the real server refuses a list by what's in it, so trying the same list again doesn't help.
    var refusedAddress: String?
    /// What the next snapshot reports. Connected only while running, and the counters always, as
    /// the real server carries them across restarts.
    var connected: Set<String> = []
    /// Devices whose handshake came since the server last read them: a snapshot doesn't report them
    /// yet, a fresh one does, and moves them to `connected`, as Go's stats do (WireGuard/server.go).
    var connectedUnread: Set<String> = []
    var totals = TrafficTotals()
    var peerTraffic: [String: TrafficTotals] = [:]
    /// Where a connected device's last handshake came from, ip:port, by tunnel address.
    var endpoints: [String: String] = [:]
    /// Each device's last handshake, by tunnel address. Reported only while running, as the real
    /// server forgets them when it stops.
    var handshakes: [String: Date] = [:]
    /// Every byte each device sent, keepalives too, by tunnel address. Reported only while running.
    var received: [String: UInt64] = [:]
    /// Reported only while running, as the real server's knocks go with it.
    var stale: StaleConfig?
    /// Other addresses' configs that knocked before `stale`, which the config page reads with it.
    var earlierStale: [StaleConfig] = []
    /// The proxy's counters, always reported, like a device's.
    var proxyTraffic = TrafficTotals()
    /// Its open connections, the devices the far end answered, and where it listens, reported only
    /// while running with the proxy on, as Go does. Nil listens where Go does on a usual hotspot.
    var proxyOpen = 0
    var proxyServed: Set<String> = []
    var proxyAddresses: [String]?
    /// The Diagnostics screen's counters, reported only while running, as the real server's start
    /// from zero with each run. With no `listening` set, it listens where the last start said.
    var diagnostics = ServerDiagnostics()
    var onRunEnd: (@MainActor (StatsServerCounts) -> Void)?
    private var listening: [String] = []
    /// The addresses of each start, comma-separated.
    private(set) var starts: [String] = []
    /// How many times a running server was stopped, not counting the stop inside each start.
    private(set) var stops = 0
    var lastSetup: WireGuardSetup? { setups.last }
    /// Every setup a start or change gave it, in order.
    private(set) var setups: [WireGuardSetup] = []
    /// Where the last start or change sent lookups to Tether's own address.
    private(set) var lastDNS: DNSChoice.Upstream?
    /// Whether the last start or change kept the devices out of the local networks.
    private(set) var lastBlockLocal: Bool?
    /// Where the config page is open to the devices, see `setPage`. A run starts with it nowhere, as
    /// the real one does.
    private(set) var page: [String] = []

    /// The Wi-Fi permission of the last start, nil for the hotspot's.
    private(set) var lastWiFi: WiFiPermission?
    /// How often it was renewed, and what a renewal throws while set, as one that ran out does.
    private(set) var renewals = 0
    var renewError: Error?

    func renewWiFi(until deadline: ContinuousClock.Instant) throws {
        if let renewError { throw renewError }
        renewals += 1
    }

    /// Every decision on the server's way out it was given after a start, see `setEgress`.
    private(set) var egress: [EgressDecision] = []
    /// What each of them is refused with while set.
    var egressError: String?
    /// While on, none is answered until `answerEgress`, as the real one answers later.
    var holdEgress = false
    private var unanswered: [@MainActor () -> Void] = []

    func setEgress(_ decision: EgressDecision, done: @escaping @MainActor (String?) -> Void) {
        egress.append(decision)
        let error = egressError
        if holdEgress { unanswered.append { done(error) } } else { done(error) }
    }

    func answerEgress() {
        let answers = unanswered
        (unanswered, holdEgress) = ([], false)
        answers.forEach { $0() }
    }

    func start(hosts: [String], setup: WireGuardSetup, dns: DNSChoice.Upstream, blockLocal: Bool, port: UInt16, wifi: WiFiPermission?) throws {
        stop()
        starts.append(hosts.joined(separator: ","))
        lastWiFi = wifi
        if let startError { throw startError }
        listening = hosts.map { Hotspot.withPort($0, port) }
        running = true
        page = []
        (carrier, carrierSeries, carrierRunningTarget) = (CarrierQuality(), 0, nil)
        do {
            try setPeers(setup, dns: dns, blockLocal: blockLocal)
        } catch {
            running = false
            throw error
        }
    }

    func stop() {
        let ended = running
        if running { stops += 1 }
        running = false
        page = []
        check = nil
        if ended { onRunEnd?(.init(diagnostics)) }
    }

    func setPage(_ hosts: [String]) {
        guard running else { return }
        page = hosts
    }

    /// The connection check (#524), reported only while running, as a real run's goes with it.
    var check: ServerCheck?
    private(set) var checkStarts = 0
    /// The last list the server had at each `cancelCheck`, to see that it came before the pause.
    private(set) var setupsAtCancel: [WireGuardSetup?] = []

    func startCheck() -> Int {
        guard running else { return 0 }
        if let check, check.state == .running { return check.id }
        checkStarts += 1
        check = ServerCheck(id: checkStarts, state: .running, internet: false, names: false)
        return checkStarts
    }

    func cancelCheck() {
        setupsAtCancel.append(lastSetup)
        if check?.state == .running { check?.state = .cancelled }
    }

    /// The addresses of each listen, comma-separated, see `listen(on:)`.
    private(set) var listens: [String] = []
    /// Thrown by every listen while set.
    var listenError: Error?

    func listen(on hosts: [String]) throws {
        guard running else { return }
        listens.append(hosts.joined(separator: ","))
        if let listenError { throw listenError }
    }

    func setPeers(_ setup: WireGuardSetup, dns: DNSChoice.Upstream, blockLocal: Bool) throws {
        // Stopped, the real server drops what it carried for the addresses it no longer lets in.
        guard running else {
            let kept = Set(setup.serverPeers.map(\.address))
            peerTraffic = peerTraffic.filter { kept.contains($0.key) }
            return
        }
        if let refusedAddress, setup.serverPeers.contains(where: { $0.address == refusedAddress }) { throw Refused() }
        setups.append(setup)
        lastDNS = dns
        lastBlockLocal = blockLocal
    }

    func snapshot() -> ServerSnapshot {
        var peers: [String: PeerStats] = [:]
        for (address, traffic) in peerTraffic { peers[address] = PeerStats(traffic: traffic) }
        if running {
            for address in connected {
                peers[address, default: PeerStats()].connected = true
                peers[address]?.endpoint = endpoints[address]
            }
            for (address, handshake) in handshakes { peers[address, default: PeerStats()].lastHandshake = handshake }
            for (address, bytes) in received { peers[address, default: PeerStats()].received = bytes }
        }
        var proxy = ProxyStats(traffic: proxyTraffic)
        if running, let on = lastSetup?.proxy, on.on {
            proxy.addresses = proxyAddresses ?? ["\(Hotspot.host):8118"]
            proxy.paused = on.paused != nil
            proxy.open = proxyOpen
            proxy.served = proxyServed
        }
        return ServerSnapshot(totals: totals, peers: peers, proxy: proxy, stale: running ? stale : nil,
                              recentStale: running ? earlierStale + [stale].compactMap(\.self) : [],
                              diagnostics: running ? runDiagnostics : ServerDiagnostics(), probes: running ? probes : [:],
                              carrier: running ? carrier : CarrierQuality(), check: running ? check : nil)
    }

    func freshSnapshot() -> ServerSnapshot {
        if running {
            connected.formUnion(connectedUnread)
            connectedUnread = []
        }
        return snapshot()
    }

    private var runDiagnostics: ServerDiagnostics {
        var d = diagnostics
        if d.listening.isEmpty { d.listening = listening }
        return d
    }

    func freeMemory() {}

    /// Each device's link, reported only while running, as Go's results go with it (#378).
    var probes: [String: LinkQuality] = [:]
    /// The addresses each `probe` asked to measure, and how many times the running ones were ended.
    private(set) var probeCalls: [String] = []
    private(set) var probeStops = 0

    func probe(_ address: String) {
        guard running else { return }
        probeCalls.append(address)
    }

    func stopProbes() {
        guard running else { return }
        probeStops += 1
        endCarrier(with: nil)
    }

    /// The carrier's result, reported only while running, and the address each `probeCarrier` asked
    /// to ping. Like Go's: each start numbers a series, which runs until `endCarrier` or a stop, a
    /// request while one runs changes nothing and gets its number, and a new run starts from nothing.
    private(set) var carrier = CarrierQuality()
    private(set) var carrierCalls: [String] = []
    private var carrierSeries = 0
    /// The address the running series pings, which its result is for. Nil with none running.
    private(set) var carrierRunningTarget: String?
    /// What a new series ends with at once, for the demos. Nil leaves it running.
    var carrierAnswer: CarrierQuality?

    @discardableResult func probeCarrier(_ target: String) -> Int {
        guard running else { return 0 }
        carrierCalls.append(target)
        var address = in_addr()
        guard inet_pton(AF_INET, target, &address) == 1 else { return 0 } // Go pings IPv4 only
        if carrier.measuring { return carrier.running }
        carrierSeries += 1
        (carrier.measuring, carrier.running, carrierRunningTarget) = (true, carrierSeries, target)
        if let carrierAnswer { endCarrier(with: carrierAnswer) }
        return carrierSeries
    }

    /// Ends the running series with `result`, its numbers for the running series' target, or with nil,
    /// as one that sent nothing: the last result stays.
    func endCarrier(with result: CarrierQuality?) {
        guard carrier.measuring else { return }
        if var result {
            (result.series, result.target, result.measuring, result.running) = (carrier.running, carrierRunningTarget, false, 0)
            carrier = result
        } else {
            (carrier.measuring, carrier.running) = (false, 0)
        }
        carrierRunningTarget = nil
    }

    /// How many times the carrier's running series alone was ended.
    private(set) var carrierStops = 0

    func stopCarrier() {
        guard running else { return }
        carrierStops += 1
        endCarrier(with: nil)
    }
}

@MainActor
final class FakePage: ConfigPageServing {
    struct Failure: Error, CustomStringConvertible {
        var description: String { "address in use" }
    }

    var respond: @MainActor (ConfigPage.Request, String, String) -> ConfigPage.Response = { _, _, _ in ConfigPage.notFound }
    var onChange: @MainActor () -> Void = {}
    var onFailure: @MainActor (Error) -> Void = { _ in }
    var onRefused: @MainActor (_ client: String) -> Void = { _ in }
    private(set) var running = false
    private(set) var readyHosts: [String] = []
    var listening: Bool { !readyHosts.isEmpty }
    /// "hosts:port" for each start, the hosts comma-separated.
    private(set) var starts: [String] = []
    private var hosts: [String] = []

    func start(hosts: [String], port: UInt16) {
        stop()
        starts.append("\(hosts.joined(separator: ",")):\(port)")
        self.hosts = hosts
        running = true
    }

    func stop() {
        running = false
        setReady([])
    }

    /// The listeners on `hosts` are ready for connections, by default all of the last start's.
    func becomeReady(_ hosts: [String]? = nil) { setReady(hosts ?? self.hosts) }

    /// The listener failed after it started, the way the real one stops itself.
    func fail() {
        stop()
        onFailure(Failure())
    }

    /// A request from a device on the hotspot.
    func ask(_ request: ConfigPage.Request, from client: String = "172.20.10.2", language: String = "en") -> ConfigPage.Response {
        respond(request, client, language)
    }

    private func setReady(_ hosts: [String]) {
        guard hosts != readyHosts else { return }
        readyHosts = hosts
        onChange()
    }
}

/// mDNS for `<name>.local`, see `HostNamePublishing`. It confirms each name at once, unless
/// `confirms` is off (still checking) or `refuses` says why not (taken by another device, say).
@MainActor
final class FakeHostName: HostNamePublishing {
    var confirms = true { didSet { onChange?() } }
    var refuses: String? { didSet { onChange?() } }
    var onChange: (@MainActor () -> Void)?
    private var asked: HostNameRecord?
    var published: HostNameRecord? { confirms && refuses == nil ? asked : nil }
    var failure: String? { asked == nil ? nil : refuses }
    /// Each change, "name address" or "name -" for taken down.
    private(set) var changes: [String] = []

    func publish(_ name: String, at address: String?, on interface: UInt32?) {
        let change = "\(name) \(address ?? "-")"
        // Nothing to take down before the first name.
        guard change != changes.last ?? "\(name) -" else { return }
        changes.append(change)
        asked = address.map { HostNameRecord(name: name, address: $0, interface: interface) }
    }
}

final class FakeSound: KeepAliveSound {
    private(set) var playing = false
    /// Started, but iOS gives it no sound.
    var silent = false
    var sounding: Bool { playing && !silent }
    /// A call holds the audio now.
    var interrupted = false
    /// A call came and went since the last round asked.
    var interruptedSinceTaken = false
    func takeInterruption() -> Bool {
        defer { interruptedSinceTaken = false }
        return interrupted || interruptedSinceTaken
    }
    var counts = SoundCounts()
    var onGaveUp: (@MainActor () -> Void)?
    func start() { playing = true }
    func stop() { playing = false }
}

/// The TCP knock (#109), with the answers a test sets and what each round asked for.
final class FakeKnocker: HotspotKnocker, @unchecked Sendable {
    var answers: [HotspotKnock] = []
    /// Runs while a round knocks, before it answers: what happens on the main actor meanwhile.
    var meanwhile: (@MainActor () -> Void)?
    private(set) var rounds: [(addresses: [String], ports: [UInt16], timeout: TimeInterval)] = []

    func knock(_ addresses: [String], ports: [UInt16], timeout: TimeInterval) async -> [HotspotKnock] {
        rounds.append((addresses, ports, timeout))
        if let meanwhile { await meanwhile() }
        return answers
    }
}
#endif

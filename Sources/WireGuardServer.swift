import Foundation
import TetherWG

/// Runs the WireGuard server from WireGuard/ (Go, linked as TetherWG.xcframework). Only the main actor calls it. The Go side is thread-safe and quick, so nothing here waits: `setEgress`, which can take a second, runs off the main thread.
@MainActor
final class WireGuardServer {
    private(set) var running = false
    var onRunEnd: (@MainActor (StatsServerCounts) -> Void)?
    private var carried = CarriedTotals()
    private var carriedDevices = CarriedDevices()
    /// The proxy's bytes from earlier runs, like a device's.
    private var carriedProxy = CarriedTotals()
    /// The run's stats at the last read Swift could decode.
    private var lastRun = ServerSnapshot()
    /// The last time stats couldn't be read, so it's logged once.
    private var statsProblem: String?
    private let log: (String) -> Void
    private let egressQueue = DispatchQueue(label: "tether.egress")

    /// `carriedDevices` is for the tests, which can't make traffic through the real server.
    init(log: @escaping (String) -> Void = { _ in }, carriedDevices: CarriedDevices = CarriedDevices()) {
        self.log = log
        self.carriedDevices = carriedDevices
    }

    /// Listens on the hotspot's addresses only, or with `wifi` on the iPhone's one address on that
    /// network, by its permission. Go leaves out an address it can't listen on, unless none works.
    /// `port` is for the tests, which can't count on 51820 being free.
    func start(hosts: [String], setup: WireGuardSetup, dns: DNSChoice.Upstream = DNSChoice.defaultUpstream,
               blockLocal: Bool = false, port: UInt16 = WireGuardSetup.port, wifi: WiFiPermission? = nil) throws {
        stop()
        // Go reads exactly 32 bytes behind each key pointer.
        guard setup.serverPrivateKey.count == 32 else { throw Failure(message: "the server key isn't 32 bytes") }
        let permission = try wifi.map { String(decoding: try JSONEncoder().encode(WiFiMessage($0)), as: UTF8.self) }
        let start = { (wifi: UnsafeMutablePointer<CChar>?) in
            setup.serverPrivateKey.withUnsafeBytes { key in
                hosts.joined(separator: ",").withCString { h in
                    TetherWGStart(UnsafeMutablePointer(mutating: h), Int32(port),
                                  UnsafeMutablePointer(mutating: key.bindMemory(to: UInt8.self).baseAddress), wifi)
                }
            }
        }
        let error = permission.map { $0.withCString { start(UnsafeMutablePointer(mutating: $0)) } } ?? start(nil)
        if let message = take(error) { throw Failure(message: message) }
        running = true
        do {
            try setPeers(setup, dns: dns, blockLocal: blockLocal)
        } catch {
            // Not left half started: HotspotSession's watcher round retries a server that isn't running.
            TetherWGStop()
            running = false
            throw error
        }
        // The lookup of the NAT64 prefix starts now, so the VPN check a few seconds on has it and
        // doesn't keep the devices out for a round while it's looked up (#277).
        _ = Self.nat64Prefix()
    }

    func stop() {
        guard running else { return }
        let last = currentRun(reading: TetherWGStats)
        carried.absorb(last.totals)
        carriedDevices.absorb(last.peers)
        carriedProxy.absorb(last.proxy.traffic)
        lastRun = ServerSnapshot() // the next run counts from zero
        TetherWGStop()
        running = false
        onRunEnd?(.init(last.diagnostics))
    }

    /// Lets in exactly the devices in `setup`. A removed device's open connections finish on their own,
    /// and what it used is dropped, as on the server. A saved device the server doesn't let in now keeps it.
    /// A paused device stays, and keeps what it used: the server closes its connections and lets nothing through.
    /// `dns` is where lookups to Tether's own address go, see `DNSChoice`, and `blockLocal` keeps the devices
    /// out of the iPhone's local networks, see `LocalNetworks`. They go in the same message, so they never disagree,
    /// and so does the proxy, on or off and paused or not, see `WireGuardSetup.proxy`.
    func setPeers(_ setup: WireGuardSetup, dns: DNSChoice.Upstream = DNSChoice.defaultUpstream, blockLocal: Bool = false) throws {
        // Also while stopped: a device removed then mustn't hand what it used to the next device
        // that gets its address.
        carriedDevices.keep(only: Set(setup.serverPeers.map(\.address)).union(setup.peers.map(\.address)))
        guard running else { return }
        let peers = setup.serverPeers
        guard peers.allSatisfy({ $0.publicKey.count == 32 }) else { throw Failure(message: "a device key isn't 32 bytes") }
        // No router mark: the server finds a router by its clients' traffic, see noticeRouter in server.go.
        let message = ConfigMessage(peers, dns: dns, blockLocal: blockLocal, proxy: setup.proxy)
        let json = String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
        let error = json.withCString { TetherWGConfigure(UnsafeMutablePointer(mutating: $0)) }
        if let message = take(error) { throw Failure(message: message) }
    }

    /// Listens on `hosts` instead, on the same port, keeping every device's session. On an error it
    /// keeps listening where it did, and Go retries that by itself if it couldn't.
    func listen(on hosts: [String]) throws {
        guard running else { return }
        let error = hosts.joined(separator: ",").withCString { TetherWGListenOn(UnsafeMutablePointer(mutating: $0)) }
        if let message = take(error) { throw Failure(message: message) }
    }

    /// Moves the running server's Wi-Fi permission to `deadline`. Throws once it ran out, or with no
    /// server on a Wi-Fi network.
    func renewWiFi(until deadline: ContinuousClock.Instant) throws {
        guard running else { throw Failure(message: "not running") }
        if let message = take(TetherWGRenewWiFi(WiFiMessage.untilMilliseconds(deadline))) { throw Failure(message: message) }
    }

    /// Has the running server go by `decision`, see egress.go. A change of route returns only once
    /// what went the old way has ended, up to about a second, so it runs off the main thread, one after
    /// another in the order asked. `done` gets why Go refused one, nil when it didn't.
    func setEgress(_ decision: EgressDecision, done: @escaping @MainActor (String?) -> Void) {
        egressQueue.async {
            let refusal: String?
            do {
                let json = String(decoding: try JSONEncoder().encode(EgressMessage(decision)), as: UTF8.self)
                refusal = take(json.withCString { TetherWGSetEgress(UnsafeMutablePointer(mutating: $0)) })
            } catch {
                refusal = "\(error)"
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(refusal) } }
        }
    }

    /// Opens the config page to the devices on exactly `hosts`, where its listener is ready now (#27).
    /// Stopped, there's nothing to tell: a start opens it nowhere. Go refuses only an address that
    /// isn't one, which is logged, and then opens it nowhere.
    func setPage(_ hosts: [String]) {
        guard running else { return }
        let error = hosts.joined(separator: ",").withCString { TetherWGSetPage(UnsafeMutablePointer(mutating: $0)) }
        if let message = take(error) { log("WireGuard: the config page can't be opened to the devices: \(message)") }
    }

    /// Pings the device at `address` through its tunnel to measure its link to this iPhone (#378). The
    /// result comes in the snapshot. Go refuses a device that isn't connected, which is logged.
    func probe(_ address: String) {
        guard running else { return }
        let error = address.withCString {
            TetherWGProbe(UnsafeMutablePointer(mutating: $0), Int32(LinkQuality.count), Int32(LinkQuality.everyMs))
        }
        if let message = take(error) { log("WireGuard: a device's link can't be measured: \(message)") }
    }

    /// Pings `target` from this iPhone to measure its link to the internet (#378), and returns the
    /// series' number: the running one's while one runs, 0 when it can't start. The result comes in the
    /// snapshot. Go refuses an address that isn't IPv4, which is logged.
    @discardableResult func probeCarrier(_ target: String) -> Int {
        guard running else { return 0 }
        var series: Int32 = 0
        let error = target.withCString {
            TetherWGProbeCarrier(UnsafeMutablePointer(mutating: $0), Int32(CarrierQuality.count), Int32(CarrierQuality.everyMs), &series)
        }
        if let message = take(error) {
            log("WireGuard: the carrier can't be measured: \(message)")
            return 0
        }
        return Int(series)
    }

    /// Starts the iPhone's part of the config page's connection check (#524), or joins the running
    /// one. The result comes in the stats under the number returned, 0 when none started.
    func startCheck() -> Int {
        guard running else { return 0 }
        return Int(TetherWGCheck())
    }

    /// Ends a running check, and returns once nothing of it is on its way out.
    func cancelCheck() {
        if running { TetherWGCancelCheck() }
    }

    /// Ends the carrier's running series alone, when Home goes behind another screen. The last result stays.
    func stopCarrier() {
        if running { TetherWGStopCarrier() }
    }

    /// Ends the running series, the carrier's too, when Tether leaves the screen. The last results stay.
    func stopProbes() {
        if running { TetherWGStopProbes() }
    }

    /// Gives memory Go's GC has freed back to iOS, on a memory warning.
    func freeMemory() {
        if running { TetherWGFreeMemory() }
    }

    /// Counters that only grow, across restarts, the totals, each device's and the proxy's. Which devices are
    /// connected, the last config that knocked but no longer works, and each address's from the last
    /// minute for the config page (#63), only while running.
    func snapshot() -> ServerSnapshot { snapshot(reading: TetherWGStats) }

    /// `snapshot()` after Go reads the devices' handshakes again, which it otherwise does a second
    /// after one at the soonest, and every 10 seconds (#388).
    func freshSnapshot() -> ServerSnapshot { snapshot(reading: TetherWGFreshStats) }

    private func snapshot(reading stats: () -> UnsafeMutablePointer<CChar>?) -> ServerSnapshot {
        let run = running ? currentRun(reading: stats) : ServerSnapshot()
        var proxy = run.proxy
        proxy.traffic = carriedProxy.apply(to: run.proxy.traffic)
        return ServerSnapshot(totals: carried.apply(to: run.totals), peers: carriedDevices.apply(to: run.peers), proxy: proxy,
                              stale: run.stale, recentStale: run.recentStale, diagnostics: run.diagnostics, probes: run.probes,
                              carrier: run.carrier, check: run.check)
    }

    /// This run's stats. Stats it can't read leave the last counters it read, so a stop still carries
    /// what the run counted, with no device shown as connected, and the failure is logged once, not
    /// every second.
    private func currentRun(reading stats: () -> UnsafeMutablePointer<CChar>?) -> ServerSnapshot {
        guard let json = take(stats()) else { return lastRun.disconnected }
        do {
            lastRun = try Stats.read(Data(json.utf8))
            statsProblem = nil
            return lastRun
        } catch {
            let problem = "WireGuard stats can't be read: \(error)"
            if problem != statsProblem { log(problem) }
            statsProblem = problem
            return lastRun.disconnected
        }
    }

    /// The NAT64 prefix the running server reaches IPv4 addresses through, like "64:ff9b::/96": the
    /// carrier's own when it has one. "" while the server first looks it up, which asking starts, and
    /// nil with no server running. It doesn't wait. There's one server in the app, see exports.go.
    nonisolated static func nat64Prefix() -> String? { take(TetherWGNAT64()) }

    struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    /// The message version both sides read, see boundary.go. A key added later doesn't change it.
    nonisolated static let messageVersion = 1

    /// The Wi-Fi permission for TetherWGStart, see configWiFi in boundary.go.
    struct WiFiMessage: Encodable {
        var v = WireGuardServer.messageVersion
        let interface: UInt32
        let prefix: String
        let untilMs: Int64
        /// Added later, so the version stays. Without it the server takes the iPhone's own route and
        /// no later decision.
        var egress: EgressMessage?

        init(_ permission: WiFiPermission) {
            interface = permission.network.index
            prefix = permission.network.cidr
            untilMs = Self.untilMilliseconds(permission.deadline)
            egress = permission.egress.map(EgressMessage.init)
        }

        /// `deadline` on the clock Go reads, see continuous in wifi.go. That clock is read first, so
        /// a suspension between the two only makes it earlier.
        static func untilMilliseconds(_ deadline: ContinuousClock.Instant) -> Int64 {
            let now = Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000)
            let left = ContinuousClock.now.duration(to: deadline).components
            return now + left.seconds * 1000 + left.attoseconds / 1_000_000_000_000_000
        }
    }

    /// A decision on where the server's own connections go, see configEgress in boundary.go.
    struct EgressMessage: Encodable {
        var v = WireGuardServer.messageVersion
        let run: UInt64
        let generation: UInt64
        let mode: String
        var interface: UInt32?
        var untilMs: Int64?

        init(_ decision: EgressDecision) {
            run = decision.run
            generation = decision.generation
            switch decision.route {
            case .off: mode = "off"
            case .follow: mode = "follow"
            case .pin(let index): (mode, interface) = ("pin", index)
            case .blocked: mode = "blocked"
            }
            untilMs = decision.deadline.map(WiFiMessage.untilMilliseconds)
        }
    }

    /// The devices for TetherWGConfigure, see configMessage in boundary.go.
    struct ConfigMessage: Encodable {
        var v = WireGuardServer.messageVersion
        let peers: [Peer]
        /// Added later, so the version stays. Without it Go keeps lookups to 10.7.0.1 inside.
        var dns: DNS?
        /// Added later, so the version stays. Always sent: without it Go lets the devices into the local networks.
        var blockLocal = false
        /// Added later, so the version stays. Always sent, off when there's none (#78).
        var proxy = Proxy()

        struct Peer: Encodable {
            let key: Data // base64 in the JSON
            let address: String
            var paused = false // added later, so the version stays
        }

        /// configProxy in WireGuard/proxy.go.
        struct Proxy: Encodable, Equatable {
            var on = false
            var paused = false
        }

        /// A DoH URL or plain servers, never both: configDNS in WireGuard/dns.go.
        struct DNS: Encodable {
            var doh: String?
            var udp: [String]?
        }
    }

    /// What TetherWGStats returns, see statsMessage in boundary.go. WireGuard/testdata/stats.json is an
    /// example Go's tests check against the real thing.
    enum Stats {
        /// Only the version, read first: another version may lack keys this one needs.
        private struct Version: Decodable {
            let v: Int
        }

        private struct Message: Decodable {
            let up: UInt64
            let down: UInt64
            let peers: [Peer]
            let stale: Stale?
            let recent: [Stale]?
            /// Missing from a server before the proxy (#78).
            let proxy: Proxy?
            /// Missing from a server before the Diagnostics screen (#256).
            let diag: ServerDiagnostics?
            /// Missing from a server before the link to this iPhone (#378).
            let probes: [Probe]?
            /// Missing from a server before the carrier was measured (#378).
            let carrier: Carrier?
            /// Missing until the first connection check (#524).
            let check: Check?

            /// checkResult in WireGuard/check.go.
            struct Check: Decodable {
                let id: Int
                let state: String
                let internet: Bool
                let names: Bool
            }

            struct Peer: Decodable {
                let address: String
                let connected: Bool
                let up: UInt64
                let down: UInt64
                let handshake: Int64 // Unix seconds, 0 for never
                let endpoint: String // "" for never
                let rx: UInt64? // added later, so the version stays
            }

            /// proxyStats in WireGuard/proxy.go.
            struct Proxy: Decodable {
                let addresses: [String]? // empty or null while it doesn't listen
                let cantListen: Bool?
                let paused: Bool
                let open: Int
                let served: [String]
                let up: UInt64
                let down: UInt64
            }

            /// probeResult in WireGuard/probe.go.
            struct Probe: Decodable {
                let address: String
                let measuring: Bool
                let sent: Int
                let got: Int
                let pingMs: Double
                let jitterMs: Double
                let tcpMs: Double
                let tcpVarMs: Double
                let at: Int64 // Unix seconds, 0 before a series ended
            }

            /// carrierResult in WireGuard/carrier.go.
            struct Carrier: Decodable {
                let series: Int? // the one behind the numbers, 0 before one ended. Missing from a server before series numbers
                let running: Int? // 0 with none
                let target: String // "" before a series
                let measuring: Bool
                let sent: Int
                let got: Int
                let pingMs: Double
                let jitterMs: Double
                let noRoute: Bool
                let at: Int64 // Unix seconds, 0 before a series ended
            }

            struct Stale: Decodable {
                let kind: String // "" for none yet
                let at: Int64 // Unix seconds
                let from: String? // "" for nowhere
            }
        }

        /// Refuses a message of a version this app doesn't read, before anything else is read from it.
        static func checkVersion(_ json: Data) throws {
            let version = try JSONDecoder().decode(Version.self, from: json).v
            guard version == WireGuardServer.messageVersion else { throw OtherVersion(version: version) }
        }

        struct OtherVersion: Error, CustomStringConvertible {
            let version: Int
            var description: String { "version \(version), this app reads \(WireGuardServer.messageVersion)" }
        }

        static func read(_ json: Data) throws -> ServerSnapshot {
            try checkVersion(json)
            let m = try JSONDecoder().decode(Message.self, from: json)
            var peers: [String: PeerStats] = [:]
            for p in m.peers {
                peers[p.address] = PeerStats(traffic: TrafficTotals(bytesUp: p.up, bytesDown: p.down), connected: p.connected,
                                             lastHandshake: p.handshake > 0 ? Date(timeIntervalSince1970: TimeInterval(p.handshake)) : nil,
                                             endpoint: p.endpoint.isEmpty ? nil : p.endpoint, received: p.rx ?? 0)
            }
            // A kind this app doesn't know says nothing, like one that isn't there.
            func stale(_ s: Message.Stale) -> StaleConfig? {
                StaleConfig.Kind(rawValue: s.kind).map {
                    StaleConfig(kind: $0, at: Date(timeIntervalSince1970: TimeInterval(s.at)), from: s.from.flatMap { $0.isEmpty ? nil : $0 })
                }
            }
            let proxy = m.proxy.map {
                ProxyStats(addresses: $0.addresses ?? [], cantListen: $0.cantListen ?? false, paused: $0.paused, open: $0.open, served: Set($0.served), traffic: TrafficTotals(bytesUp: $0.up, bytesDown: $0.down))
            } ?? ProxyStats()
            var probes: [String: LinkQuality] = [:]
            for p in m.probes ?? [] {
                probes[p.address] = LinkQuality(measuring: p.measuring, sent: p.sent, got: p.got, ping: p.pingMs, jitter: p.jitterMs,
                                                tcpPing: p.tcpMs, tcpJitter: p.tcpVarMs,
                                                at: p.at > 0 ? Date(timeIntervalSince1970: TimeInterval(p.at)) : nil)
            }
            let carrier = m.carrier.map {
                CarrierQuality(measuring: $0.measuring, target: $0.target.isEmpty ? nil : $0.target, sent: $0.sent, got: $0.got,
                               ping: $0.pingMs, jitter: $0.jitterMs, noRoute: $0.noRoute,
                               at: $0.at > 0 ? Date(timeIntervalSince1970: TimeInterval($0.at)) : nil,
                               series: $0.series ?? 0, running: $0.running ?? 0)
            } ?? CarrierQuality()
            // A state this app doesn't know says nothing, like no check.
            let check = m.check.flatMap { c in
                ServerCheck.State(rawValue: c.state).map { ServerCheck(id: c.id, state: $0, internet: c.internet, names: c.names) }
            }
            return ServerSnapshot(totals: TrafficTotals(bytesUp: m.up, bytesDown: m.down), peers: peers, proxy: proxy,
                                  stale: m.stale.flatMap(stale), recentStale: (m.recent ?? []).compactMap(stale),
                                  diagnostics: m.diag ?? ServerDiagnostics(), probes: probes, carrier: carrier, check: check)
        }
    }
}

extension WireGuardServer {
    /// The Go server's lines since the last call, for the shared log, see golog.go. It works with no
    /// server running, so a server that stopped leaves its last lines. A message this app can't read
    /// becomes a line that says so.
    nonisolated static func takeLog() -> [DebugLog.Line] {
        guard let json = take(TetherWGLog()) else { return [] }
        do {
            return try ServerLog.read(Data(json.utf8))
        } catch {
            return [DebugLog.Line(at: Date(), text: "go: the server's log can't be read: \(error)")]
        }
    }

    /// What TetherWGLog returns, see logMessage in golog.go. WireGuard/testdata/log.json is an example
    /// Go's tests check against the real thing.
    enum ServerLog {
        private struct Message: Decodable {
            let lines: [Line]
            let dropped: Int

            struct Line: Decodable {
                let at: Int64 // Unix milliseconds
                let text: String
            }
        }

        /// Each line marked as the server's with "go:", after a line for any it lost.
        static func read(_ json: Data) throws -> [DebugLog.Line] {
            try Stats.checkVersion(json)
            let m = try JSONDecoder().decode(Message.self, from: json)
            var lines = m.lines.map { DebugLog.Line(at: Date(timeIntervalSince1970: TimeInterval($0.at) / 1000), text: "go: \($0.text)") }
            if m.dropped > 0 {
                lines.insert(DebugLog.Line(at: lines.first?.at ?? Date(), text: "go: \(m.dropped) earlier lines were lost"), at: 0)
            }
            return lines
        }
    }
}

private extension ServerSnapshot {
    /// The same counters, with no device connected or knocking: what's known when a read fails.
    var disconnected: ServerSnapshot {
        var s = self
        for address in s.peers.keys { s.peers[address]?.connected = false }
        s.proxy = ProxyStats(traffic: s.proxy.traffic)
        s.stale = nil
        s.recentStale = []
        s.check = nil // nothing says it still runs
        return s
    }
}

/// Reads and frees a string Go returned.
private func take(_ p: UnsafeMutablePointer<CChar>?) -> String? {
    guard let p else { return nil }
    defer { TetherWGFree(p) }
    return String(cString: p)
}

extension WireGuardServer.ConfigMessage {
    /// The devices the server lets in, paused or not, where lookups to Tether's own address go, and the proxy.
    init(_ peers: [WireGuardSetup.Peer], dns: DNSChoice.Upstream? = nil, blockLocal: Bool = false, proxy: WireGuardSetup.Proxy? = nil) {
        let message: DNS? = switch dns {
        case let .doh(url): DNS(doh: url.absoluteString)
        case let .servers(servers): DNS(udp: servers)
        case nil: nil
        }
        self.init(peers: peers.map { Peer(key: $0.publicKey, address: $0.address, paused: $0.paused != nil) }, dns: message, blockLocal: blockLocal,
                  proxy: Proxy(on: proxy?.on ?? false, paused: proxy?.paused != nil))
    }
}

import Foundation

/// The keep-alive sound's trouble since Tether started, see `KeepAliveSound.counts`. It only grows.
struct SoundCounts: Codable, Equatable, Sendable {
    /// Calls, Siri and alarms that took the audio.
    var interruptions = 0
    /// Times it couldn't be made to play again.
    var gaveUp = 0
}

/// The server's counters a session row uses, numbers only: the one place the stats touch
/// `ServerDiagnostics`, whose texts hold addresses.
struct StatsServerCounts: Codable, Equatable, Sendable {
    var rejected: UInt64 = 0
    var tcpTried: UInt64 = 0
    var tcpFailed: UInt64 = 0
    var udpFailed: UInt64 = 0

    static func + (a: Self, b: Self) -> Self {
        func sum(_ x: UInt64, _ y: UInt64) -> UInt64 { x.addingReportingOverflow(y).overflow ? .max : x + y }
        return Self(rejected: sum(a.rejected, b.rejected), tcpTried: sum(a.tcpTried, b.tcpTried),
                    tcpFailed: sum(a.tcpFailed, b.tcpFailed), udpFailed: sum(a.udpFailed, b.udpFailed))
    }
}

extension StatsServerCounts {
    init(_ diagnostics: ServerDiagnostics) {
        self.init(rejected: diagnostics.rejected, tcpTried: diagnostics.tcpTried, tcpFailed: diagnostics.tcpFailed,
                  udpFailed: diagnostics.udpFailed)
    }
}

/// What `HotspotSession` says of sharing, as it happens.
enum StatsEvent: Equatable {
    /// The server started, the first time or again.
    case started
    /// The hotspot went, or its address changed and the server stopped for it.
    case hotspotLost
    /// The server didn't start with the hotspot on.
    case serverFailed
    /// Tether stopped sharing itself, or was told to.
    case stopped(StatsSession.EndReason)
    /// A watcher round, a move to or from the background, or the sound giving up.
    case round
    /// A device was paused or removed.
    case devicesChanged
    /// A run of the server ended with these counters.
    case runEnded(StatsServerCounts)
}

/// Where sharing stands as an event happens. Memory only, never encoded: it names devices by id.
struct StatsRound {
    var now: Date
    /// The devices that aren't paused, and those of them connected.
    var devices: Set<UUID> = []
    var connected: Set<UUID> = []
    var inBackground = false
    var onCall = false
    var keptOut = false
    var ipv6Only = false
    var vpnRule = false
    var dns = StatsSession.DNS.cloudflare
    var sound = SoundCounts()
    /// The running server's counters, zero while there's none.
    var server = StatsServerCounts()
    /// Both only grow, across the server's runs.
    var traffic: UInt64 = 0
    var proxyTraffic: UInt64 = 0
}

/// Makes a session summary of what `HotspotSession` says, and the daily row (#430). The session
/// under way is kept on a file, so one iOS ended is told at the next launch. Nothing is recorded
/// while stats are off, before Home's note on it was on screen, or in a build with nowhere to send,
/// which also leaves a release's file alone. Foundation only, so `swift test` covers it.
///
/// A session starts with the server and ends when Tether stops it, or once the hotspot or WireGuard
/// has been gone for `Notifier.goneFor`: the hotspot's network also goes when its last device leaves,
/// and a device that comes back shouldn't make a second session. Times are wall clock, so a clock set
/// during a session changes its length (never below zero), and a length covers time iOS had Tether
/// suspended.
@MainActor
final class StatsRecorder {
    /// Beside the queue, so it's left out of backups with it.
    static var defaultURL: URL { StatsQueue.defaultURL.deletingLastPathComponent().appendingPathComponent("stats-session.json") }

    /// Finished rows that wait for the queue, at most.
    static let maxFinished = 5
    /// How often a session's progress alone is written.
    static let saveEvery: TimeInterval = 60
    static let daysKept = 31

    private let center: StatsCenter
    private let url: URL
    /// Nil when this version or iOS isn't one the server takes: nothing is recorded then.
    private let source: StatsSource?
    private let log: @MainActor (String) -> Void

    private var open: Open?
    /// The counters as `open` began. Memory only: they run from launch, through time stats may have
    /// been off, and a session read from the file is never gone on with.
    private var base = Baseline()
    /// A session that's followed only to know when it ends: it began while nothing could be recorded,
    /// or stats were turned off during it. Never with `open`.
    private var excluded: Excluded?
    /// Devices seen gone, not yet for long enough to be a drop, by id. The file has them without.
    private var missing: [UUID: Missing] = [:]
    private var present: Set<UUID> = []
    private var finished: [Finished] = []
    /// The file has been read. Until it is, nothing is written over it.
    private var loaded = false
    private var onFile = false
    private var saved: (at: Date, checkpoint: Checkpoint)?

    private struct Open: Codable {
        var start: Date
        var alive: Date
        var source: StatsSource
        /// Not sharing since, and why the session ends if sharing doesn't come back.
        var gone: Gone?
        var peak = 0
        var drops = Drops()
        /// The devices in `missing`, for a relaunch.
        var pending: [Missing] = []
        var restarts = 0
        var interruptions = 0
        var keepaliveFailed = false
        var data: UInt64 = 0
        var proxyUsed = false
        /// Of the server's runs that ended, and of the running one.
        var carried = StatsServerCounts()
        var run = StatsServerCounts()
        var inBackground = false
        var ipv6Only = false
        var vpnRule = false
        var dns = StatsSession.DNS.cloudflare

        func row(_ reason: StatsSession.EndReason, end: Date) -> StatsSession {
            func count(_ n: Int) -> Int { min(max(n, 0), StatsSession.maxCount) }
            let server = carried + run
            return StatsSession(
                day: Stats.day(end), appVersion: source.appVersion, iosMajor: source.iosMajor, iphoneFamily: source.iphoneFamily,
                length: .init(seconds: end.timeIntervalSince(start)), endReason: reason, devicesPeak: .init(count: peak),
                drops: count(drops.all), dropsInCall: count(drops.inCall), dropsInBackground: count(drops.inBackground),
                audioInterruptions: count(interruptions), keepaliveFailed: keepaliveFailed, serverRestarts: count(restarts),
                handshakesRejected: server.rejected > 0, tcpFailedShare: .init(failed: server.tcpFailed, tried: server.tcpTried),
                udpSendFailed: server.udpFailed > 0, proxyUsed: proxyUsed, ipv6Only: ipv6Only, vpnRule: vpnRule, dns: dns,
                data: .init(bytes: data))
        }
    }

    private struct Baseline {
        var sound = SoundCounts()
        var traffic: UInt64 = 0
        var proxy: UInt64 = 0
    }

    private struct Excluded {
        var goneSince: Date?
    }

    private struct Gone: Codable, Equatable {
        var since: Date
        var reason: StatsSession.EndReason
    }

    private struct Missing: Codable, Equatable {
        var since: Date
        /// As when the device was first seen gone.
        var onCall: Bool
        var inBackground: Bool
    }

    private struct Drops: Codable, Equatable {
        var all = 0
        var inCall = 0
        var inBackground = 0

        mutating func add(_ device: Missing) {
            all += 1
            if device.onCall { inCall += 1 }
            if device.inBackground { inBackground += 1 }
        }
    }

    private struct Finished: Codable {
        var row: StatsSession
        /// When it began, so one from before stats were last turned on is refused.
        var start: Date
    }

    private struct Saved: Codable {
        var open: Open?
        var finished: [Finished]
    }

    /// What's written as soon as it changes.
    private struct Checkpoint: Equatable {
        var start: Date?
        var gone: Gone?
        var restarts: Int?
        var drops: Drops?
        var pending: [Missing]?
        var inBackground: Bool?
        var keepaliveFailed: Bool?
        var finished: Int
    }

    init(center: StatsCenter, url: URL = StatsRecorder.defaultURL, source: StatsSource?, now: Date = Date(),
         log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.center = center
        self.url = url
        self.source = source
        self.log = log
        center.onOff = { [weak self] in self?.forget() }
        if center.isOn { load(now: now) } else { forget() }
    }

    /// Whether anything of a session is held, for the tests.
    var holdsData: Bool { open != nil || !missing.isEmpty || !present.isEmpty || !finished.isEmpty }

    private var stale: Bool { center.defaults.bool(forKey: Stats.staleSessionKey) }
    private var allowed: Bool { center.isOn && center.config != nil && center.sharingNoteShown && source != nil }

    func record(_ event: StatsEvent, _ round: StatsRound) {
        if stale { deleteFile() }
        load(now: round.now)
        guard let source else { return }
        if !allowed { exclude() }
        if case let .runEnded(counts) = event {
            if let carried = open?.carried { open?.carried = carried + counts }
            open?.run = .init()
            return // what stopped it says the rest
        }
        closeIfGoneTooLong(round)
        if excluded != nil || !allowed {
            followExcluded(event, now: round.now)
        } else {
            switch event {
            case .started:
                if open == nil {
                    begin(round, source: source)
                } else {
                    open?.restarts += 1
                    open?.gone = nil
                }
                follow(round)
            case .hotspotLost:
                leave(.hotspotOff, round)
            case .serverFailed:
                leave(.unknown, round)
            case let .stopped(reason):
                follow(round)
                if let gone = open?.gone {
                    close(gone.reason, end: gone.since)
                } else {
                    close(reason, end: round.now)
                }
            case .round:
                follow(round)
            case .devicesChanged:
                keepOnly(round.devices)
            case .runEnded:
                break
            }
        }
        retire(now: round.now)
    }

    /// The daily row, once a UTC day. `devices` is nil while the setup can't be read.
    func day(devices: Int?, expires: Date?, now: Date) {
        guard allowed, let source, let devices else { return }
        let today = Stats.day(now)
        let recorded = center.defaults.stringArray(forKey: Stats.dayRowsKey) ?? []
        guard !recorded.contains(today) else { return }
        // Claimed first, so a Tether ended in between makes no second row, only none. Best effort:
        // UserDefaults reaches the disk a moment later, and a deleted app forgets its days.
        center.defaults.set(Array((recorded + [today]).suffix(Self.daysKept)), forKey: Stats.dayRowsKey)
        let row = StatsDay(day: today, appVersion: source.appVersion, iosMajor: source.iosMajor, iphoneFamily: source.iphoneFamily,
                           devicesSetUp: .init(count: devices), daysUntilExpiry: .init(expires: expires, now: now))
        if center.add([.day(row)], from: now, now: now) == .retryLater {
            center.defaults.set(recorded, forKey: Stats.dayRowsKey)
        }
    }

    /// Stats went off: what was recorded goes, and the session under way is left out whole.
    func forget() {
        exclude()
        finished = []
        deleteFile()
    }

    // MARK: A session left out

    /// What was taken of the session under way goes at once: from here only its end is followed.
    private func exclude() {
        if let open { excluded = Excluded(goneSince: open.gone?.since) }
        open = nil
        base = .init()
        missing = [:]
        present = []
    }

    private func followExcluded(_ event: StatsEvent, now: Date) {
        switch event {
        case .started: excluded = Excluded()
        case .hotspotLost, .serverFailed: if excluded?.goneSince == nil { excluded?.goneSince = now }
        case .stopped: excluded = nil
        case .round, .devicesChanged, .runEnded: break
        }
    }

    // MARK: The session under way

    private func begin(_ round: StatsRound, source: StatsSource) {
        open = Open(start: round.now, alive: round.now, source: source)
        base = Baseline(sound: round.sound, traffic: round.traffic, proxy: round.proxyTraffic)
        missing = [:]
        present = []
    }

    /// Takes in a round: who came and went and, while sharing, how far the counters got. A session
    /// whose sharing is gone ends where it went, so nothing later is in it unless sharing comes back.
    private func follow(_ round: StatsRound) {
        keepOnly(round.devices)
        guard var session = open else { return }
        let connected = round.connected.intersection(round.devices)
        // Gone while kept out for want of a VPN, a device couldn't have come back, so it's no drop.
        // One already gone by then stays one.
        if !round.keptOut {
            for id in present.subtracting(connected) {
                missing[id] = Missing(since: round.now, onCall: round.onCall, inBackground: round.inBackground)
            }
        }
        for id in connected { missing[id] = nil }
        present = connected
        for (id, device) in missing where Self.over(device.since, now: round.now) {
            session.drops.add(device)
            missing[id] = nil
        }
        session.pending = pending
        if session.gone == nil {
            session.alive = round.now
            session.peak = max(session.peak, connected.count)
            session.interruptions = round.sound.interruptions - base.sound.interruptions
            session.keepaliveFailed = round.sound.gaveUp > base.sound.gaveUp
            session.data = round.traffic > base.traffic ? round.traffic - base.traffic : 0
            session.proxyUsed = round.proxyTraffic > base.proxy
            session.run = round.server
            session.inBackground = round.inBackground
            session.ipv6Only = session.ipv6Only || round.ipv6Only
            session.vpnRule = round.vpnRule
            session.dns = round.dns
        }
        open = session
    }

    private var pending: [Missing] { missing.values.sorted { $0.since < $1.since } }

    /// A device removed or paused isn't a drop, nor waits to be one.
    private func keepOnly(_ devices: Set<UUID>) {
        present.formIntersection(devices)
        missing = missing.filter { devices.contains($0.key) }
        open?.pending = pending
    }

    /// Sharing stopped, and may come back: the devices that were connected are gone as of now.
    private func leave(_ reason: StatsSession.EndReason, _ round: StatsRound) {
        var round = round
        round.connected = []
        follow(round)
        if open?.gone == nil { open?.gone = Gone(since: round.now, reason: reason) }
    }

    private func closeIfGoneTooLong(_ round: StatsRound) {
        if let since = excluded?.goneSince, Self.over(since, now: round.now) { excluded = nil }
        guard let gone = open?.gone, Self.over(gone.since, now: round.now) else { return }
        // The drops first: every device still missing has been gone as long as sharing has.
        for (id, device) in missing where round.devices.contains(id) { open?.drops.add(device) }
        close(gone.reason, end: gone.since)
    }

    /// `Notifier.goneFor` has passed, also when the clock was set back, as `Notifier` counts it.
    private static func over(_ since: Date, now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(since)
        return elapsed < 0 || elapsed >= Notifier.goneFor
    }

    private func close(_ reason: StatsSession.EndReason, end: Date) {
        if let open { finished.append(Finished(row: open.row(reason, end: end), start: open.start)) }
        open = nil
        missing = [:]
        present = []
    }

    /// Finished rows go to the file first, and then to the queue. The other way round, a Tether ended
    /// in between would find the session still under way on the file and tell it twice, the second
    /// time as ended by iOS. This way the same row twice is the most that can happen.
    private func retire(now: Date) {
        if save(now: now) { handOff(now: now) }
        finished = Array(finished.suffix(Self.maxFinished)) // of those the queue couldn't take
        save(now: now)
    }

    /// The finished rows go to the queue, the oldest first, and off the file once it has them.
    private func handOff(now: Date) {
        while let next = finished.first {
            guard center.add([.session(next.row)], from: next.start, now: now) != .retryLater else { return }
            finished.removeFirst()
        }
    }

    // MARK: The file

    /// Reads what an earlier launch left. A session on it was ended with no warning, so it's over now.
    private func load(now: Date) {
        guard !loaded, center.isOn, center.config != nil, !stale, let source else { return }
        // Written without the new note seen: never read into a row. Before the read, or a file that can't
        // be read yet would wait and count once the note is seen.
        guard center.sharingNoteShown else { return deleteFile() }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            loaded = StatsQueue.isMissing(error) // not before the iPhone's first unlock, say
            return
        }
        onFile = true
        saved = nil
        loaded = true
        if let file = try? JSONDecoder().decode(Saved.self, from: data) {
            let here = finished
            finished = file.finished
            handOff(now: now) // on the file already: they go before the recovered one can push one out
            if var old = file.open {
                for device in old.pending where Self.over(device.since, now: now) { old.drops.add(device) }
                let reason = old.gone?.reason ?? (old.source == source ? .iosEnded : .unknown)
                finished.append(Finished(row: old.row(reason, end: old.gone?.since ?? old.alive), start: old.start))
            }
            finished += here
        }
        retire(now: now)
    }

    /// Writes what there is to keep. False when the file is left behind what's here.
    @discardableResult
    private func save(now: Date) -> Bool {
        guard loaded else { return true } // nothing of this launch is on it
        guard open != nil || !finished.isEmpty else {
            if onFile { deleteFile() }
            return true
        }
        let checkpoint = Checkpoint(start: open?.start, gone: open?.gone, restarts: open?.restarts, drops: open?.drops,
                                    pending: open?.pending, inBackground: open?.inBackground, keepaliveFailed: open?.keepaliveFailed,
                                    finished: finished.count)
        if let saved, saved.checkpoint == checkpoint, (0..<Self.saveEvery).contains(now.timeIntervalSince(saved.at)) { return true }
        do {
            try StatsQueue.write(JSONEncoder().encode(Saved(open: open, finished: finished)), to: url)
            saved = (now, checkpoint)
            onFile = true
            return true
        } catch {
            log("stats: couldn't keep the session: \(error)")
            return !onFile
        }
    }

    /// Deletes the file, or marks it stale so it isn't read until it's gone.
    private func deleteFile() {
        saved = nil
        do {
            try StatsQueue.delete(url)
            onFile = false
            loaded = true // nothing left to read
            if stale { center.willChange?() } // the Stats screen says it's still to be deleted
            center.defaults.removeObject(forKey: Stats.staleSessionKey)
        } catch {
            loaded = false
            center.defaults.set(true, forKey: Stats.staleSessionKey)
            log("stats: couldn't delete the session: \(error)")
        }
    }
}

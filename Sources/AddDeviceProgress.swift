import Foundation

/// How far adding one device has got, for the Add a device sheet. It follows the device behind the
/// code that was ready when the sheet opened: that device keeps its id when it's claimed, by a
/// download from the page or its first handshake, and is listed from then on. A scanned code is
/// claimed only by the handshake, so its last steps tick together.
struct AddDeviceProgress: Equatable {
    enum Step: Equatable {
        case toDo
        /// The device is listed and its tunnel isn't on yet.
        case waiting
        case done
    }

    /// The device, once it's listed.
    let device: WireGuardSetup.Peer?
    /// Something is on the hotspot. Tether can't tell which device it is. On a Wi-Fi network it can't
    /// see a device join at all, so this ticks with the config.
    let joined: Step
    let config: Step
    let tunnel: Step
    /// Listed with its config while the total limit is reached (#512): it can't connect, so the
    /// sheet ends there, saying so. A paused one ends by its pause.
    let heldByTotal: Bool

    var finished: Bool { tunnel == .done }

    /// The sheet's four steps in order (M12): join the hotspot, install WireGuard, get the config into
    /// it, turn it on. Tether can't see the app installed, so the install step ticks with the config:
    /// only WireGuard can use it.
    var steps: [Step] { [joined, config, config, tunnel] }
    /// The first step that isn't done, 1 to 4, the one the person is on. Nil once it connects.
    var current: Int? { steps.firstIndex { $0 != .done }.map { $0 + 1 } }
    /// Listed with its config but paused, so it can't connect until it's resumed: a device given a new
    /// config keeps its pause (M1). The sheet ends there instead of waiting.
    var heldByPause: Bool { !finished && device?.paused != nil }
    /// The sheet keeps the screen on until then: the page hands out the config only while Tether is
    /// on screen, and a locked iPhone isn't.
    var keepsScreenAwake: Bool { !finished && !heldByTotal }

    /// What VoiceOver says when steps tick off by themselves since `old`, nil when none did. Otherwise
    /// a VoiceOver user doesn't hear the sheet move on (#175). A scan ticks the last three steps at
    /// once, and the connection says it all.
    func announcement(after old: AddDeviceProgress) -> String? {
        if finished, !old.finished, let device { return String(localized: "\(device.name) is connected", bundle: Copy.bundle) }
        if heldByTotal, !old.heldByTotal, let device { return String(localized: "\(device.name) is set up, but the total data limit keeps it out", bundle: Copy.bundle) }
        // The sheet ends there, so its pause says it all.
        if heldByPause, !old.heldByPause, let device { return String(localized: "\(device.name) is paused, so it can't connect yet", bundle: Copy.bundle) }
        let before = old.steps, now = steps
        let ticked = now.indices.filter { now[$0] == .done && before[$0] != .done }.map { String($0 + 1) }
        guard let last = ticked.last else { return nil }
        if ticked.count == 1 { return String(localized: "Step \(last) done", bundle: Copy.bundle) }
        let others = ticked.dropFirst().dropLast().reduce(ticked[0], Copy.listed)
        return String(localized: "Steps \(others) and \(last) done", bundle: Copy.bundle)
    }

    /// Under the end of the sheet's steps at the total limit (#512).
    static func totalEnd(replacing: Bool, until resets: String) -> String {
        let has = replacing ? String(localized: "It has its new config.", bundle: Copy.bundle) : String(localized: "It has its config.", bundle: Copy.bundle)
        return Copy.sentences(has, Copy.totalReached(until: resets))
    }

    init(ready: WireGuardSetup.Peer.ID?, peers: [WireGuardSetup.Peer], connected: Set<String>, hotspotOn: Bool, wiFi: Bool = false,
         totalBlocked: Bool = false) {
        device = ready.flatMap { id in peers.first { $0.id == id } }
        let isConnected = device.map { connected.contains($0.address) } ?? false
        config = device == nil ? .toDo : .done
        joined = wiFi ? config : hotspotOn || isConnected ? .done : .toDo
        tunnel = isConnected ? .done : device == nil ? .toDo : .waiting
        heldByTotal = totalBlocked && !isConnected && device != nil && device?.paused == nil
    }
}

/// A name typed for a device, on Add a device once it connects or through Rename on its screen.
enum DeviceName {
    /// Longer names are cut, which still fits a list row.
    static let maxLength = 40

    /// The name as it's saved: without the spaces around it, and cut to `maxLength`.
    static func saved(_ typed: String) -> String {
        String(typed.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxLength))
    }

    /// What to save, or nil when there's nothing to: a blank field, or the name it has once it's
    /// cut. Done without a change saves nothing, so a store that can't save doesn't say a rename
    /// failed, and a name saved by Done isn't saved again when the sheet goes.
    static func toSave(typed: String, current: String) -> String? {
        let name = saved(typed)
        return name.isEmpty || name == current ? nil : name
    }
}

/// Add a device's naming step, from the moment the code's device first connects (#173). It stays
/// with that device while its tunnel drops and comes back, so the draft is filled once, and a
/// close while it's down still saves it.
struct AddDeviceNaming: Equatable {
    private(set) var device: WireGuardSetup.Peer.ID?
    var draft = ""

    /// Starts the step, with the device's name, the first time it connects. Later changes leave it be.
    mutating func follow(_ progress: AddDeviceProgress) {
        guard device == nil, progress.finished, let peer = progress.device else { return }
        device = peer.id
        draft = peer.name
    }

    /// The device and the name to save, or nil when there's nothing to save: no step yet, no
    /// change (see `DeviceName.toSave`), or the device was removed meanwhile.
    func change(in peers: [WireGuardSetup.Peer]) -> (id: WireGuardSetup.Peer.ID, name: String)? {
        guard let device, let peer = peers.first(where: { $0.id == device }),
              let name = DeviceName.toSave(typed: draft, current: peer.name) else { return nil }
        return (device, name)
    }
}

/// How the device in Add a device goes through Tether, its first question (#78): WireGuard, all of
/// it, or the proxy, with no app.
enum AddDeviceWay: Hashable {
    case wireGuard, proxy
}

/// Add a device's proxy path (#78): its last step ticks off once the far end answers a device
/// through the proxy that it hadn't answered lately when the screen opened, and stays ticked. The
/// proxy's connections and bytes can't tell: a TV already on it opens and moves them too (#285),
/// and a connection let in may still fail its lookup and load nothing.
struct ProxyProgress: Equatable {
    /// The devices already on the proxy: every one served in the first `settling` of a listening
    /// proxy, since a server that just started knows none yet and Go marks a busy device again
    /// every 10 s. With the server stopped or a read failed, the list is empty and says nothing,
    /// and the next listening read starts the `settling` again. A device leaves once Go drops it
    /// after 2 minutes without traffic, so it counts as new again. After the proxy stopped, Go's
    /// list may start empty (a rebuilt server knows nobody), so for `forgets` after it came back a
    /// device missing from it may only be quiet, and stays. A new `run` is a stop too, for a restart
    /// no read saw.
    private var opened: Set<String> = []
    private var listeningSince: Date?
    private var stopped = false
    private var run = 0
    private var keepUntil: Date?
    private(set) var working = false
    static let settling: TimeInterval = 12
    /// How long Go keeps a quiet device in the list, `servedFor` in proxy.go.
    static let forgets: TimeInterval = 120

    init(at stats: ProxyStats, now: Date = .now) {
        follow(stats, now: now)
    }

    mutating func follow(_ stats: ProxyStats, now: Date = .now) {
        if stats.run != run, listeningSince != nil {
            stopped = true
            listeningSince = nil
        }
        run = stats.run
        guard !stats.addresses.isEmpty else {
            if listeningSince != nil { stopped = true }
            listeningSince = nil
            return
        }
        if listeningSince == nil, stopped { keepUntil = now.addingTimeInterval(Self.forgets) }
        let since = listeningSince ?? now
        listeningSince = since
        if now.timeIntervalSince(since) < Self.settling {
            opened.formUnion(stats.served)
            return
        }
        if !stats.served.isSubset(of: opened) { working = true }
        if let keepUntil, now < keepUntil {
            opened.formUnion(stats.served)
        } else {
            opened.formIntersection(stats.served)
        }
    }
}

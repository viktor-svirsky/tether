import Foundation

/// What the config page answers. It hands out the config only while the add window is open and
/// Tether is on screen, the same as the QR code. The proxy's PAC (#346), which holds no key, at any
/// time, with the proxy on or off. A download comes back as `.download` for the session to save, see
/// `HotspotSession.pageResponse`. A HEAD adds nothing. It keeps the last download, so the same link
/// fetched again soon gets the same config: a browser or download manager that fetches twice mustn't
/// list a second device.
struct ConfigPageHandler {
    /// What the session knows for this request.
    struct Inputs {
        /// The add window is open, so the server lets the ready device in.
        let letIn: Bool
        let onScreen: Bool
        let ready: WireGuardSetup.Ready?
        /// Where the config points, see `HotspotSession.deviceHost`.
        let host: String?
        /// The ready device's config pointing at `host`.
        let config: String?
        /// Each address's config that knocked but no longer works, read for this request.
        let stale: [StaleConfig]
        /// Where Tether listens. A request from there came through a tunnel that works, or from the
        /// iPhone itself, so a stale config isn't its.
        let hosts: [String]
        let now: Date
        /// The code for the download link of the page this request gets, new with each page, see
        /// `ConfigPage.downloadPath`.
        let nonce: String
        /// Where each device whose tunnel is live connects from, the address alone, see
        /// `PeerActivity`. WireGuard on Apple devices and wg-quick send the page's address around the
        /// tunnel, so a device asks from there. Devices behind one router share it, and go out
        /// through the router's tunnel.
        var live: [String] = []
        /// The devices reach the iPhone's local networks, see `LocalNetworks`.
        var localNetworks = false
        /// The visitor's, see `ConfigPage.language`.
        var language = "en"
    }

    enum Decision: Equatable {
        case answer(ConfigPage.Response)
        /// Save `ready` as a device pointing at `host`, then answer with its config.
        case download(WireGuardSetup.Ready, host: String, config: String)
    }

    /// How long the same link gets the same download. A browser that fetches twice does it within a
    /// second or two (#160). Short, as the link stays in the browser's history and download list.
    static let repeatWithin: TimeInterval = 5

    /// The last download, its link's code, and where its config points: a repeat goes out only while a
    /// new download would point there too, not once the iPhone's name stops being answered, say.
    private var lastDownload: (client: String, nonce: String, host: String, at: Date, response: ConfigPage.Response, endedWindow: Bool)?
    /// Why the page last failed, so a page that fails every round is logged once.
    private var problem: String?

    func answer(_ request: ConfigPage.Request, from client: String, _ inputs: Inputs) -> Decision {
        let state: ConfigPage.State = !inputs.letIn ? .openAddDevice : !inputs.onScreen ? .openTether
            : inputs.ready == nil ? .noConfig : .ready
        let address = PeerStats.address(client)
        // Its own knock first (#63): other devices may knock too, and old keys may be anyone's.
        let knocks = address.map { address in inputs.hosts.contains { ConfigPage.sameAddress($0, address) } } == true ? []
            : inputs.stale.filter { $0.shown(at: inputs.now) }
        let stale: ConfigPage.Stale? = knocks.contains { knock in
            knock.kind == .device && address.map { ConfigPage.sameAddress(PeerStats.address(knock.from) ?? "", $0) } == true
        } ? .thisDevice
            : knocks.contains { $0.kind == .server } ? .oldKeys : nil
        let tunnel: ConfigPage.Tunnel? = address.map { address in
            (inputs.hosts + inputs.live).contains { ConfigPage.sameAddress($0, address) } ? .connected : .notConnected
        }
        // Only while a download could happen anyway: a closed window or Tether off screen hands out
        // no key, a repeated one neither (#160). But a window that this download ended, a guest's new
        // config (#525), still repeats it. And only for the same link: devices behind one router,
        // and every request through the proxy or a tunnel, ask from one address.
        let repeated = lastDownload.flatMap {
            (state == .ready || $0.endedWindow && inputs.onScreen) && $0.client == client && $0.nonce == request.nonce
                && $0.host == inputs.host && inputs.now.timeIntervalSince($0.at) < Self.repeatWithin ? $0.response : nil
        }
        switch request {
        case .page:
            return .answer(ConfigPage.page(state, stale: stale, tunnel: tunnel, nonce: inputs.nonce, language: inputs.language))
        case .pageHead:
            return .answer(ConfigPage.page(state, stale: stale, tunnel: tunnel, nonce: inputs.nonce, language: inputs.language).forHead)
        case .configHead:
            if let repeated { return .answer(repeated.forHead) }
            guard state == .ready, let config = inputs.config else { return .answer(ConfigPage.page(state, stale: stale, tunnel: tunnel, nonce: inputs.nonce, status: .notFound, language: inputs.language).forHead) }
            return .answer(ConfigPage.config(config, fileName: WireGuardSetup.fileName(for: "")).forHead)
        case .config:
            if let repeated { return .answer(repeated) }
            guard state == .ready, let ready = inputs.ready, let host = inputs.host, let config = inputs.config else {
                return .answer(ConfigPage.page(state, stale: stale, tunnel: tunnel, nonce: inputs.nonce, status: .notFound, language: inputs.language))
            }
            return .download(ready, host: host, config: config)
        case .configWithoutToken: return .answer(ConfigPage.page(state, stale: stale, tunnel: tunnel, nonce: inputs.nonce, status: .notFound, language: inputs.language))
        case .pac, .pacHead:
            // Where the request came in: one listener for each family (`HotspotSession.boundHosts`). Named
            // with the proxy off too, see `ConfigPage.pac`.
            let v6 = (address ?? client).contains(":")
            let proxy = inputs.hosts.first { $0.contains(":") == v6 }
            let pac = ConfigPage.pac(proxy: proxy, localNetworks: inputs.localNetworks, own: inputs.hosts)
            return .answer(request == .pacHead ? pac.forHead : pac)
        case .notFound: return .answer(ConfigPage.notFound)
        case .notGet: return .answer(ConfigPage.notGet)
        case .malformed: return .answer(ConfigPage.malformed)
        }
    }

    /// The session saved the device and answers with `response`.
    /// `nonce`: the code in the link it was fetched with. A download without one is never repeated.
    /// `host`: where its config points. `endedWindow`: the add window ended with it.
    mutating func downloaded(_ response: ConfigPage.Response, by client: String, nonce: String?, host: String, at now: Date, endedWindow: Bool = false) {
        lastDownload = nonce.map { (client, $0, host, now, response, endedWindow) }
    }

    /// That config mustn't be handed out again: the hotspot went, the keys started over, a device was removed, or Add a device opened.
    mutating func forget() {
        lastDownload = nil
    }

    /// The line to log for this failure, nil when the last one said the same.
    mutating func failed(_ error: String) -> String? {
        guard error != problem else { return nil }
        problem = error
        return "config page: \(error)"
    }

    /// A page that listens again logs its next failure.
    mutating func listening() {
        problem = nil
    }
}

import Foundation
import Network

// Wi-Fi mode: sharing with the devices on a Wi-Fi network the iPhone has joined, a travel router's
// with no internet of its own, say, instead of on Personal Hotspot. The network isn't the
// iPhone's, so it's opt-in each time, see `HotspotSession.approveWiFi`, and WireGuard is the only
// way in. Foundation only, so `swift test` covers it.

/// A Wi-Fi interface's IPv4 network, see `Interfaces.wifi(at:in:)`.
struct WiFiNetwork: Equatable, Sendable {
    var name: String
    var index: UInt32
    /// The iPhone's address there, where the devices reach Tether.
    var address: String
    var prefixLength: Int
    /// The interface's IPv6 link-local addresses. iOS makes another one for each Wi-Fi network, by its
    /// name, so it tells apart two networks that give the iPhone the same addresses.
    var linkLocal: [String] = []

    /// The network itself, like "192.168.8.0/24".
    var cidr: String {
        let base = Self.bits(address).map { $0 & mask } ?? 0
        return "\(base >> 24).\(base >> 16 & 255).\(base >> 8 & 255).\(base & 255)/\(prefixLength)"
    }

    /// Whether `address`, IPv4 or IPv4 written as IPv6, is in this network. A name isn't.
    func contains(_ address: String) -> Bool {
        guard let other = Self.bits(address), let own = Self.bits(self.address) else { return false }
        return other & mask == own & mask
    }

    var mask: UInt32 { prefixLength <= 0 ? 0 : ~0 << (32 - min(prefixLength, 32)) }

    static func bits(_ address: String) -> UInt32? {
        let v4 = IPv4Address(address) ?? IPv6Address(address).flatMap { $0.isIPv4Mapped ? $0.asIPv4 : nil }
        return v4?.rawValue.reduce(0) { $0 << 8 | UInt32($1) }
    }
}

/// The Wi-Fi network as the path monitor sees it, which tells one network from the next. A change
/// in it, or its loss, ends an approval.
struct WiFiPath: Equatable, Sendable {
    var name: String
    var index: UInt32
    var gateways: [String] = []


    static func ipv4(_ gateways: [NWEndpoint]) -> [String] {
        gateways.compactMap {
            if case .hostPort(.ipv4(let address), _) = $0 { "\(address)" } else { nil }
        }.sorted()
    }
}

extension WiFiPath {
    /// Nil without a Wi-Fi interface. By its type, not the name en0, and whatever `status` says: a
    /// network with no internet of its own counts.
    init?(_ path: NWPath) {
        guard let wifi = path.availableInterfaces.first(where: { $0.type == .wifi }) else { return nil }
        self.init(name: wifi.name, index: UInt32(wifi.index), gateways: Self.ipv4(path.gateways))
    }
}

/// What "Share over this Wi-Fi" is confirmed for: the network as it was seen then. One that went or
/// changed since, or a long gap in between, makes it stale, see `HotspotSession.approveWiFi`.
struct WiFiOffer: Equatable, Sendable {
    let network: WiFiNetwork
    let observation: Int
}

/// What `HotspotSession` shares on. A change from one to another stops the server and starts it anew.
enum SharingMode: Equatable, Sendable {
    case off
    /// Personal Hotspot.
    case hotspot
    case wifi(WiFiNetwork)
}

/// Why an approval ended by itself. A Stop, the idle stop and the battery say so as on the hotspot.
enum WiFiEnd: Equatable, Sendable {
    /// The network was lost, or another one joined.
    case networkChanged
    /// The same network gave the iPhone another address.
    case addressChanged
    /// Tether couldn't watch the network for a while, during a phone call, say.
    case interrupted
    /// Personal Hotspot came on.
    case hotspot
}

/// The permission the server gets with a start on a Wi-Fi network, see wifi.go: it runs out after
/// `deadline` unless renewed.
struct WiFiPermission: Equatable, Sendable {
    let network: WiFiNetwork
    let deadline: ContinuousClock.Instant
    /// Where the server's own connections go from the start. Without it, no later decision is taken.
    var egress: EgressDecision?
}

/// Where the server's own connections go on a Wi-Fi network, see egress.go. The devices stay on the
/// Wi-Fi whichever it is.
enum EgressRoute: Equatable, Sendable {
    /// The iPhone's own route, with no deadline: the switch is off.
    case off
    /// The iPhone's own route.
    case follow
    /// One interface's, by its index, also around a VPN.
    case pin(UInt32)
    case blocked
}

/// One decision on where they go, see configEgress in boundary.go.
struct EgressDecision: Equatable, Sendable {
    /// The server's run it's for, so one meant for an earlier run is refused.
    let run: UInt64
    /// Grows with each decision, so an older one is refused.
    let generation: UInt64
    let route: EgressRoute
    /// When it runs out unless renewed, nil for `.off`.
    let deadline: ContinuousClock.Instant?
}

/// Where the server's own connections go by the cellular data switch (#507), and why, for the screens.
enum CellularUse: Equatable, Sendable {
    /// The switch is off, or Tether isn't sharing on a Wi-Fi network: the iPhone's own route.
    case off
    /// Only share through a VPN is on, which wins: the iPhone's own route.
    case onlyThroughVPN
    /// A VPN was seen: the iPhone's own route, through it.
    case vpn
    /// Whether a VPN is on can't be told: the iPhone's own route, which can be the Wi-Fi.
    case unknownVPN
    /// Cellular data, by its interface's index.
    case cellular(UInt32)
    /// No VPN and no cellular data: the devices have no internet through Tether.
    case noCellular

    /// The precedence of #507. `vpn` reads the routes, only when they decide.
    init(onWiFi: Bool, useCellular: Bool, onlyThroughVPN: Bool, vpn: () -> Interfaces.PinReading, cellular: UInt32?) {
        if !onWiFi || !useCellular {
            self = .off
        } else if onlyThroughVPN {
            self = .onlyThroughVPN
        } else {
            self = switch vpn() {
            case .detected: .vpn
            case .unknown: .unknownVPN
            case .clear: cellular.map(CellularUse.cellular) ?? .noCellular
            }
        }
    }

    var route: EgressRoute {
        switch self {
        case .off: .off
        case .onlyThroughVPN, .vpn, .unknownVPN: .follow
        case .cellular(let index): .pin(index)
        case .noCellular: .blocked
        }
    }

    /// The devices' traffic doesn't go by the iPhone's own route: it's pinned to cellular, or nowhere.
    var leavesItsRoute: Bool {
        switch route {
        case .off, .follow: false
        case .pin, .blocked: true
        }
    }

    /// What the log says once it changes to this.
    var logText: String {
        switch self {
        case .off: "off, devices follow this iPhone's connection"
        case .onlyThroughVPN: "Only share through a VPN is on, so devices follow this iPhone's connection"
        case .vpn: "a VPN is on, so devices follow this iPhone's connection"
        case .unknownVPN: "can't tell whether a VPN is on, so devices follow this iPhone's connection, which can be the Wi-Fi"
        case .cellular: "devices use it"
        case .noCellular: "none, so devices have no internet through Tether"
        }
    }

    /// The one interface cellular data goes through, by the cellular path monitor: none without a
    /// satisfied path, or with two, which can be either data line.
    static func interface(satisfied: Bool, indices: [Int]) -> UInt32? {
        let found = Set(indices)
        guard satisfied, found.count == 1, let index = found.first, index > 0 else { return nil }
        return UInt32(index)
    }

    static func interface(_ path: NWPath) -> UInt32? {
        interface(satisfied: path.status == .satisfied, indices: path.availableInterfaces.filter { $0.type == .cellular }.map(\.index))
    }
}

/// What the screens say about cellular data on Wi-Fi (#507).
enum CellularText {
    /// Under the switch.
    static var help: String { String(localized: "Uses this iPhone's cellular data even when the Wi-Fi has internet. Your carrier's data charges apply. A VPN stays in use, but Tether can't notice every VPN, or one the instant it starts.", bundle: Copy.bundle) }

    /// The Wi-Fi card's line while the switch is on, nil where there's nothing to say: it's off, or
    /// the devices are kept out, which the status card says.
    static func state(_ use: CellularUse, keptOut: Bool) -> String? {
        guard !keptOut else { return nil }
        return switch use {
        case .off: nil
        // Under Only share through a VPN, devices that get through do so with a VPN on.
        case .onlyThroughVPN, .vpn: String(localized: "A VPN is on, so devices follow this iPhone's internet connection.", bundle: Copy.bundle)
        case .unknownVPN: String(localized: "Tether couldn't check for a VPN, so devices follow this iPhone's internet connection and may use the Wi-Fi.", bundle: Copy.bundle)
        case .cellular: String(localized: "Devices use this iPhone's cellular data.", bundle: Copy.bundle)
        case .noCellular: String(localized: "Cellular data isn't available, so devices have no internet through Tether.", bundle: Copy.bundle)
        }
    }

    /// The confirmation's line about the devices' internet. With `cellularOnly`, the Wi-Fi's own isn't
    /// what they get.
    static func devices(_ count: Int, cellularOnly: Bool) -> String {
        if cellularOnly {
            return count == 0
                ? String(localized: "The devices you add can use this iPhone's cellular data.", bundle: Copy.bundle)
                : String(localized: "Your \(count) devices can use this iPhone's cellular data.", bundle: Copy.bundle)
        }
        return count == 0
            ? String(localized: "The devices you add can use this iPhone's cellular data. If the Wi-Fi has its own internet, they use that instead.", bundle: Copy.bundle)
            : String(localized: "Your \(count) devices can use this iPhone's cellular data. If the Wi-Fi has its own internet, they use that instead.", bundle: Copy.bundle)
    }
}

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
}

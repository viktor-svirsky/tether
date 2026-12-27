import Network
import XCTest
@testable import TetherCore

final class WiFiNetworkTests: XCTestCase {
    private func network(_ address: String, _ prefix: Int, index: UInt32 = 14) -> WiFiNetwork {
        WiFiNetwork(name: "en0", index: index, address: address, prefixLength: prefix)
    }

    func testTheNetworkIsTheOneOfTheWiFiInterfaceNotOfAName() {
        let other = WiFiNetwork(name: "en0", index: 3, address: "192.168.9.2", prefixLength: 24)
        let wifi = WiFiNetwork(name: "en7", index: 14, address: "192.168.8.2", prefixLength: 24)
        XCTAssertEqual(Interfaces.wifi(at: 14, in: [other, wifi]), wifi)
        XCTAssertNil(Interfaces.wifi(at: 5, in: [other, wifi]))
    }

    func testOnlyAUsableAddressAndMaskCount() {
        for (address, prefix) in [("169.254.7.7", 16), ("192.0.0.2", 29), ("127.0.0.1", 8), ("0.0.0.0", 24), ("224.0.0.1", 24),
                                  ("255.255.255.255", 24), ("192.168.8.0", 24), ("192.168.8.255", 24), ("192.168.8.2", 31),
                                  ("192.168.8.2", 32), ("192.168.8.2", 0), ("11.1.1.1", 7), ("fe80::1", 64)] {
            XCTAssertNil(Interfaces.wifi(at: 14, in: [network(address, prefix)]), "\(address)/\(prefix)")
        }
        for (address, prefix) in [("192.168.8.2", 24), ("172.20.10.3", 28), ("198.18.0.2", 15), ("100.70.0.9", 10), ("10.0.0.5", 16)] {
            XCTAssertNotNil(Interfaces.wifi(at: 14, in: [network(address, prefix)]), "\(address)/\(prefix)")
        }
    }

    /// The server keeps the whole network out of the devices' reach, and couldn't keep the tunnel's.
    func testANetworkOverTheTunnelsIsRefused() {
        for (address, prefix) in [("10.0.0.5", 8), ("10.7.0.9", 24), ("10.7.0.1", 30), ("10.6.0.2", 15)] {
            XCTAssertNil(Interfaces.wifi(at: 14, in: [network(address, prefix)]), "\(address)/\(prefix)")
        }
    }

    /// A CLAT or link-local address next to the usable one changes nothing. Two usable ones are two
    /// networks, and only one could be kept out of reach.
    func testOneUsableNetworkExactly() {
        let good = network("192.168.8.2", 24)
        XCTAssertEqual(Interfaces.wifi(at: 14, in: [network("169.254.7.7", 16), good, network("192.0.0.2", 32)]), good)
        XCTAssertNil(Interfaces.wifi(at: 14, in: [good, network("192.168.9.2", 24)]))
    }

    func testTheNetworkAndWhatIsInIt() {
        let wifi = network("192.168.9.2", 23)
        XCTAssertEqual(wifi.cidr, "192.168.8.0/23")
        for inside in ["192.168.8.0", "192.168.9.255", "192.168.8.1", "::ffff:192.168.9.1"] { XCTAssertTrue(wifi.contains(inside), inside) }
        for outside in ["192.168.10.1", "1.1.1.1", "fd00::1", "dns.controld.com", ""] { XCTAssertFalse(wifi.contains(outside), outside) }
    }

    /// The path's IPv4 gateways tell one network from the next. Its IPv6 ones come and go on one.
    func testOnlyTheIPv4GatewaysOfAPathCount() {
        let gateways: [NWEndpoint] = [.hostPort(host: "fe80::1", port: 0), .hostPort(host: "192.168.8.1", port: 0),
                                      .hostPort(host: "192.168.8.254", port: 0), .service(name: "x", type: "_x._tcp", domain: "local", interface: nil)]
        XCTAssertEqual(WiFiPath.ipv4(gateways.reversed()), ["192.168.8.1", "192.168.8.254"])
    }

    /// The iPhone's own, read the way the app reads them. No mask reads as a wrong one.
    func testEveryReadNetworkHasItsInterfaceAndMask() {
        for network in Interfaces.ipv4Networks() {
            XCTAssertGreaterThan(network.index, 0, network.name)
            XCTAssertTrue((1...32).contains(network.prefixLength), "\(network.name) /\(network.prefixLength)")
            XCTAssertNotEqual(network.name, "lo0")
            // No mask read short: a LAN's is never /1 to /7, and the address is inside its own network.
            XCTAssertTrue(network.contains(network.address), network.name)
        }
        XCTAssertFalse(Interfaces.ipv4Networks().isEmpty, "this Mac has no IPv4 address")
        XCTAssertTrue(Interfaces.ipv4Networks().contains { !$0.linkLocal.isEmpty }, "no interface's link-local address was read")
        for network in Interfaces.ipv4Networks() {
            for address in network.linkLocal { XCTAssertTrue(address.hasPrefix("fe80:") && address.hasSuffix("%\(network.name)"), address) }
        }
    }
}
